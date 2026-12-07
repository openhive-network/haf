#include <hive/plugins/sql_serializer/operation_stage.hpp>

#include <hive/plugins/sql_serializer/copy_stream.hpp>

#include <fc/log/logger.hpp>
#include <fc/thread/thread.hpp>
#include <fc/time.hpp>

#include <libpq-fe.h>

#include <algorithm>
#include <sstream>
#include <stdexcept>
#include <string_view>
#include <vector>

namespace hive { namespace plugins { namespace sql_serializer {

namespace {

using pg_result_ptr = std::unique_ptr< PGresult, decltype( &PQclear ) >;

constexpr int64_t MB = 1024 * 1024;

pg_result_ptr exec_checked( PGconn* conn, const std::string& sql, ExecStatusType expected )
{
  pg_result_ptr result( PQexec( conn, sql.c_str() ), &PQclear );
  if ( PQresultStatus( result.get() ) != expected )
    throw std::runtime_error( "The operation stage's `" + sql + "' failed: " + PQerrorMessage( conn ) );
  return result;
}

std::string joined( const std::vector< std::string >& names )
{
  std::ostringstream text;
  for ( const auto& name : names )
    text << ( &name == &names.front() ? "" : ", " ) << name;
  return text.str();
}

} // namespace

void operation_stage::pg_connection_closer::operator()( PGconn* conn ) const
{
  PQfinish( conn );
}

void operation_stage::pg_cancel_freer::operator()( PGcancel* cancel ) const
{
  PQfreeCancel( cancel );
}

operation_stage::operation_stage( std::string db_url, settings stage_settings )
  : _db_url( std::move( db_url ) )
  , _settings( stage_settings )
  , _coverage_logged_at( fc::time_point::now() )
{
  _thread = std::thread( [this]{ run(); } );
}

operation_stage::~operation_stage()
{
  stop();
}

void operation_stage::stop()
{
  {
    std::lock_guard< std::mutex > lock( _mutex );
    if ( _stopping )
      return;
    _stopping = true;
    try
    {
      if ( _conn )
        _conn->cancel_query();
    }
    catch ( const std::exception& e )
    {
      wlog( "Could not cancel the operation stage's query in progress: ${e}; stopping waits for it", ( "e", e.what() ) );
    }
    for ( PGcancel* cancel : { _target_cancel.get(), _source_cancel.get() } )
    {
      char error[ 256 ];
      if ( cancel && !PQcancel( cancel, error, sizeof( error ) ) )
        wlog( "Could not cancel the operation stage's load in progress: ${e}; stopping waits for it", ( "e", error ) );
    }
  }
  _cv.notify_one();
  if ( _thread.joinable() )
    _thread.join();
}

bool operation_stage::stopping()
{
  std::lock_guard< std::mutex > lock( _mutex );
  return _stopping;
}

void operation_stage::run()
{
  fc::set_thread_name( "sql[stage]" );
  fc::thread::current().set_name( "sql[stage]" );
  for ( ;; )
  {
    {
      std::unique_lock< std::mutex > lock( _mutex );
      if ( _cv.wait_for( lock, STEP_INTERVAL, [this]{ return _stopping; } ) )
        return;
    }

    try
    {
      step();
    }
    catch ( const std::exception& e )
    {
      drop_connections();
      if ( !stopping() )
        elog( "The operation stage's step failed: ${e}; the next step retries it, applications read hafd.operations meanwhile", ( "e", e.what() ) );
    }
  }
}

void operation_stage::connect_if_needed( bool for_loading )
{
  if ( !_conn )
  {
    auto conn = std::make_unique< pqxx::connection >( _db_url );
    std::lock_guard< std::mutex > lock( _mutex );
    _conn = std::move( conn );
  }
  if ( !for_loading || ( _target && _source ) )
    return;

  pg_connection_ptr target( PQconnectdb( _db_url.c_str() ) );
  pg_connection_ptr source( PQconnectdb( _db_url.c_str() ) );
  for ( PGconn* conn : { target.get(), source.get() } )
    if ( PQstatus( conn ) != CONNECTION_OK )
      throw std::runtime_error( "Cannot connect to load the operation stage: " + std::string( PQerrorMessage( conn ) ) );
  pg_cancel_ptr target_cancel( PQgetCancel( target.get() ) );
  pg_cancel_ptr source_cancel( PQgetCancel( source.get() ) );

  std::lock_guard< std::mutex > lock( _mutex );
  _target = std::move( target );
  _source = std::move( source );
  _target_cancel = std::move( target_cancel );
  _source_cancel = std::move( source_cancel );
}

void operation_stage::drop_connections()
{
  std::unique_ptr< pqxx::connection > conn;
  pg_connection_ptr target;
  pg_connection_ptr source;
  pg_cancel_ptr target_cancel;
  pg_cancel_ptr source_cancel;
  std::lock_guard< std::mutex > lock( _mutex );
  // the hold key goes with the control connection
  _holding = false;
  conn = std::move( _conn );
  target_cancel = std::move( _target_cancel );
  source_cancel = std::move( _source_cancel );
  target = std::move( _target );
  source = std::move( _source );
}

int64_t operation_stage::cap_bytes( const settings& stage_settings, pqxx::transaction_base& tx )
{
  if ( stage_settings.cap_mb > 0 )
    return stage_settings.cap_mb * MB;
  return tx.exec( "SELECT pg_size_bytes( current_setting( 'shared_buffers' ) ) AS shared_buffers" )[ 0 ][ "shared_buffers" ].as< int64_t >() * CAP_PERCENT / 100;
}

void operation_stage::read_cap()
{
  if ( _cap_bytes > 0 )
    return;
  pqxx::nontransaction tx( *_conn );
  _cap_bytes = cap_bytes( _settings, tx );
}

void operation_stage::step()
{
  connect_if_needed( false );
  read_cap();

  int64_t consumers = 0;
  std::vector< std::string > ignored;
  {
    pqxx::nontransaction tx( *_conn );
    for ( const auto& row : tx.exec_params(
        "SELECT name, retained FROM hive.operation_stage_consumers( $1, $2, " + ignored_array( tx ) + ", $3 )"
        , _cap_bytes, LOOKAHEAD_BLOCKS, RETAIN_MARGIN_BLOCKS ) )
    {
      ++consumers;
      if ( !row[ "retained" ].as< bool >() )
        ignored.push_back( row[ "name" ].as< std::string >() );
    }
  }

  std::sort( ignored.begin(), ignored.end() );

  if ( consumers > 0 && !_active )
    ilog( "The operation stage starts: ${n} contexts consume it; it stages up to ${mb} MB of chunks, up to ${l} blocks past the fastest",
      ( "n", consumers )( "mb", _cap_bytes / MB )( "l", LOOKAHEAD_BLOCKS ) );
  if ( consumers > 0 && ignored != _ignored )
    ilog( "The operation stage ignores ${i} of its ${n} consumers: each needs more than its ${mb} MB, until it needs ${m} blocks' worth of chunks less or catches up: ${c}",
      ( "i", ignored.size() )( "n", consumers )( "mb", _cap_bytes / MB )( "m", RETAIN_MARGIN_BLOCKS )( "c", joined( ignored ) ) );
  _ignored = std::move( ignored );

  update_hold( consumers > 0 );
  log_coverage();

  if ( consumers == 0 && _released )
    return;
  // without consumers it drops every chunk, those of an earlier run or that a reader held at an earlier step too
  const bool released_all = release();

  if ( consumers == 0 )
  {
    if ( _active )
      ilog( "The operation stage stops: no context consumes it" );
    _active = false;
    _released = released_all;
    return;
  }
  _active = true;
  _released = false;

  while ( !stopping() )
  {
    int32_t first_block = 0;
    {
      pqxx::nontransaction tx( *_conn );
      const pqxx::result next = tx.exec_params(
        "SELECT hive.operation_stage_next_chunk( $1, $2, " + ignored_array( tx ) + ", $3 ) AS first_block"
        , _cap_bytes, LOOKAHEAD_BLOCKS, RETAIN_MARGIN_BLOCKS );
      if ( next[ 0 ][ "first_block" ].is_null() )
        return;
      first_block = next[ 0 ][ "first_block" ].as< int32_t >();
    }
    load_chunk( first_block );
  }
}

void operation_stage::update_hold( bool has_consumers )
{
  std::string unheld_because;
  if ( !has_consumers )
    unheld_because = "no context consumes the stage";
  else
  {
    pqxx::nontransaction tx( *_conn );
    const pqxx::row haf = tx.exec(
      "SELECT COALESCE( hive.get_sync_state()::TEXT, '' ) AS state, COALESCE( ( SELECT MAX( consistent_block ) FROM hafd.hive_state ), 0 ) AS head" )[ 0 ];
    const auto now = fc::time_point::now();
    const int64_t head = haf[ "head" ].as< int64_t >();
    if ( head != _head )
    {
      _head = head;
      _head_moved_at = now;
    }
    if ( haf[ "state" ].as< std::string >() == "LIVE" )
      unheld_because = "HAF is live";
    else if ( now - _head_moved_at >= fc::seconds( HOLD_STALL_TIMEOUT.count() ) )
      unheld_because = "HAF's head " + std::to_string( _head ) + " has not moved for " + std::to_string( HOLD_STALL_TIMEOUT.count() ) + " s";
  }

  const bool hold = unheld_because.empty();
  if ( hold == _holding )
    return;

  pqxx::nontransaction tx( *_conn );
  if ( hold )
  {
    // refused only while another session, another hived's stager, holds the consumers back already: retried next step
    if ( !tx.exec( "SELECT pg_try_advisory_lock( hive.operation_stage_hold_key() ) AS taken" )[ 0 ][ "taken" ].as< bool >() )
      return;
    ilog( "The operation stage holds its consumers back while HAF dumps its massive sync, at HAF's head ${h}: they are given blocks up to the last staged chunk boundary below it, at most 19,999 blocks behind it",
      ( "h", _head ) );
  }
  else
  {
    tx.exec( "SELECT pg_advisory_unlock( hive.operation_stage_hold_key() )" );
    ilog( "The operation stage stops holding its consumers back: ${why}", ( "why", unheld_because ) );
  }
  _holding = hold;
}

void operation_stage::log_coverage()
{
  const auto now = fc::time_point::now();
  if ( now - _coverage_logged_at < fc::seconds( COVERAGE_LOG_INTERVAL.count() ) )
    return;

  const auto percent = []( int64_t covered, int64_t fallback ) { return covered * 100 / std::max< int64_t >( covered + fallback, 1 ); };
  std::ostringstream coverage;
  {
    pqxx::nontransaction tx( *_conn );
    for ( const auto& row : tx.exec( "SELECT name, covered, fallback FROM hive.operation_stage_take_coverage()" ) )
    {
      const int64_t covered = row[ "covered" ].as< int64_t >();
      const int64_t fallback = row[ "fallback" ].as< int64_t >();
      auto& total = _coverage[ row[ "name" ].as< std::string >() ];
      total.first += covered;
      total.second += fallback;
      coverage << ( coverage.tellp() > 0 ? "; " : "" ) << row[ "name" ].as< std::string >() << " " << covered << " covered, "
        << fallback << " fallback (" << percent( covered, fallback ) << "%), since hived started " << total.first << " covered, "
        << total.second << " fallback (" << percent( total.first, total.second ) << "%)";
    }
  }

  if ( coverage.tellp() > 0 )
    ilog( "PROFILE: The operation stage's coverage of the consumers' attaches over the last ${t} s: ${c}",
      ( "t", ( now - _coverage_logged_at ).to_seconds() )( "c", coverage.str() ) );
  _coverage_logged_at = now;
}

bool operation_stage::release()
{
  std::vector< std::string > dropped;
  std::vector< std::string > kept;
  {
    pqxx::nontransaction tx( *_conn );
    const std::string lock_timeout = std::to_string( DROP_LOCK_TIMEOUT.count() ) + " ms";
    for ( const auto& row : tx.exec_params(
        "SELECT chunk_table, dropped FROM hive.operation_stage_release( $1, $2, $3::INTERVAL, FALSE, " + ignored_array( tx ) + ", $4 )"
        , _cap_bytes, LOOKAHEAD_BLOCKS, lock_timeout, RETAIN_MARGIN_BLOCKS ) )
      ( row[ "dropped" ].as< bool >() ? dropped : kept ).push_back( row[ "chunk_table" ].as< std::string >() );
  }

  if ( !dropped.empty() )
    ilog( "The operation stage dropped ${n} chunks: ${c}", ( "n", dropped.size() )( "c", joined( dropped ) ) );
  if ( !kept.empty() )
    ilog( "The operation stage keeps ${n} chunks a reader held for over ${ms} ms, to drop later: ${c}",
      ( "n", kept.size() )( "ms", DROP_LOCK_TIMEOUT.count() )( "c", joined( kept ) ) );
  return kept.empty();
}

std::string operation_stage::ignored_array( pqxx::transaction_base& tx ) const
{
  std::ostringstream array;
  array << "ARRAY[";
  for ( const auto& name : _ignored )
    array << ( &name == &_ignored.front() ? "" : ", " ) << tx.quote( name );
  array << "]::TEXT[]";
  return array.str();
}

void operation_stage::load_chunk( int32_t first_block )
{
  connect_if_needed( true );
  PGconn* const target = _target.get();
  PGconn* const source = _source.get();
  const auto start = fc::time_point::now();
  const std::string first = std::to_string( first_block );

  exec_checked( target, "BEGIN", PGRES_COMMAND_OK );
  const char* const values[] = { first.c_str() };
  const pg_result_ptr created(
    PQexecParams( target, "SELECT chunk_table, source_query FROM hive.operation_stage_create_chunk( $1::INTEGER )", 1, nullptr, values, nullptr, nullptr, 0 ), &PQclear );
  if ( PQresultStatus( created.get() ) != PGRES_TUPLES_OK )
    throw std::runtime_error( "Creating the operation stage chunk of block " + first + " failed: " + PQerrorMessage( target ) );
  const std::string chunk_table = PQgetvalue( created.get(), 0, 0 );
  const std::string source_query = PQgetvalue( created.get(), 0, 1 );

  // COPY FREEZE needs to be a top-level statement of the transaction that created the table
  exec_checked( source, "COPY ( " + source_query + " ) TO STDOUT (FORMAT binary)", PGRES_COPY_OUT );
  exec_checked( target, "COPY " + chunk_table + " FROM STDIN (FORMAT binary, FREEZE)", PGRES_COPY_IN );
  const int64_t rows = stream_copy_rows( source, target, "Reading the operations of " + chunk_table, "Loading " + chunk_table );
  exec_checked( target, "SELECT hive.operation_stage_register_chunk( " + first + ", " + std::to_string( rows ) + " )", PGRES_TUPLES_OK );
  const pg_result_ptr commit = exec_checked( target, "COMMIT", PGRES_COMMAND_OK );
  if ( std::string_view( PQcmdStatus( commit.get() ) ) != "COMMIT" )
    throw std::runtime_error( "The load of " + chunk_table + " was rolled back: " + PQcmdStatus( commit.get() ) );

  const pg_result_ptr size = exec_checked( target, "SELECT bytes FROM hafd.operation_stage_chunks WHERE first_block = " + first, PGRES_TUPLES_OK );
  ilog( "PROFILE: The operation stage loaded ${c} with blocks ${f}..${l}: ${r} rows, ${mb} MB, ${t} s",
    ( "c", chunk_table )( "f", first_block )( "l", first_block + 9'999 )( "r", rows )
    ( "mb", PQntuples( size.get() ) == 1 ? static_cast< int64_t >( std::stoll( PQgetvalue( size.get(), 0, 0 ) ) ) / MB : int64_t( 0 ) )
    ( "t", ( fc::time_point::now() - start ).count() / 1'000'000.0 ) );
}

} } } // namespace hive::plugins::sql_serializer
