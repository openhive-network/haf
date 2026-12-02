#include <hive/plugins/sql_serializer/massive_sync_vacuum.hpp>

#include <hive/plugins/sql_serializer/queries_commit_data_processor.h>
#include <hive/plugins/sql_serializer/vacuum_cleaner.h>

#include <appbase/application.hpp>

#include <fc/log/logger.hpp>
#include <fc/thread/thread.hpp>
#include <fc/time.hpp>

#include <chrono>
#include <vector>

namespace hive { namespace plugins { namespace sql_serializer {

namespace {

struct locked_table
{
  std::string table;
  std::string lock_holders;
};

std::vector< locked_table > read_locked_tables( const pqxx::result& rows )
{
  std::vector< locked_table > tables;
  for ( const auto& row : rows )
    tables.push_back( { row[ "locked_table" ].as< std::string >(), row[ "lock_holders" ].as< std::string >() } );
  return tables;
}

// A call of hive.disable/restore_insert_autovacuum_of_irreversible, which returns the tables it could not lock.
std::string insert_autovacuum_query( const char* function )
{
  return std::string( "SELECT locked_table, lock_holders FROM hive." ) + function + "( '"
    + std::to_string( insert_autovacuum_restorer::LOCK_TIMEOUT.count() ) + " ms'::INTERVAL )";
}

std::vector< locked_table > exec_hived_api( const std::string& db_url, appbase::application& app, const std::string& query, const std::string& description )
{
  std::vector< locked_table > locked;
  queries_commit_data_processor processor(
      db_url
    , description
    , "autovacuum"
    , [&query, &locked]( const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx ) -> data_processor::data_processing_status {
        locked = read_locked_tables( tx.exec( query ) );
        return data_processor::data_processing_status();
      }
    , nullptr
    , app
  );
  processor.trigger( data_processor::data_chunk_ptr(), 0 );
  processor.join();
  return locked;
}

void warn_not_restored( const std::vector< locked_table >& locked )
{
  for ( const auto& t : locked )
    wlog( "Insert autovacuum of ${t} is still off: its lock was not granted within ${ms} ms, it is retried in ${r} s; held by ${h}",
      ( "t", t.table )( "ms", insert_autovacuum_restorer::LOCK_TIMEOUT.count() )
      ( "r", std::chrono::duration_cast< std::chrono::seconds >( insert_autovacuum_restorer::RETRY_INTERVAL ).count() )( "h", t.lock_holders ) );
}

// Waiting for a table lock holds back only the vacuum thread: the writers' COPY does not conflict with VACUUM.
// The wait outlasts deadlock_timeout, after which PostgreSQL cancels an autovacuum that blocks it.
constexpr std::chrono::milliseconds PASS_LOCK_TIMEOUT{ 10'000 };

} // namespace

insert_autovacuum_restorer::insert_autovacuum_restorer( std::string db_url, appbase::application& app )
  : _db_url( std::move( db_url ) )
  , _app( app )
{
}

insert_autovacuum_restorer::~insert_autovacuum_restorer()
{
  stop_retrying();
}

bool insert_autovacuum_restorer::restore()
{
  stop_retrying();
  const auto locked = exec_hived_api( _db_url, _app, insert_autovacuum_query( "restore_insert_autovacuum_of_irreversible" ), "Restore insert autovacuum of irreversible tables" );
  if ( locked.empty() )
    return true;

  warn_not_restored( locked );
  {
    std::lock_guard< std::mutex > lock( _mutex );
    _stopping = false;
  }
  _thread = std::thread( [this]{ retry_until_restored(); } );
  return false;
}

void insert_autovacuum_restorer::stop_retrying()
{
  {
    std::lock_guard< std::mutex > lock( _mutex );
    _stopping = true;
  }
  _cv.notify_one();
  if ( _thread.joinable() )
    _thread.join();
}

void insert_autovacuum_restorer::retry_until_restored()
{
  fc::set_thread_name( "sql[autovac]" );
  fc::thread::current().set_name( "sql[autovac]" );
  for ( ;; )
  {
    {
      std::unique_lock< std::mutex > lock( _mutex );
      if ( _cv.wait_for( lock, RETRY_INTERVAL, [this]{ return _stopping; } ) )
        return;
    }

    try
    {
      pqxx::connection conn( _db_url );
      pqxx::work tx( conn );
      const auto locked = read_locked_tables( tx.exec( insert_autovacuum_query( "restore_insert_autovacuum_of_irreversible" ) ) );
      tx.commit();
      if ( locked.empty() )
      {
        ilog( "Insert autovacuum of the irreversible tables is back on" );
        return;
      }
      warn_not_restored( locked );
    }
    catch ( const std::exception& e )
    {
      elog( "Turning insert autovacuum of the irreversible tables back on failed: ${e}; it is retried in ${r} s",
        ( "e", e.what() )( "r", std::chrono::duration_cast< std::chrono::seconds >( RETRY_INTERVAL ).count() ) );
    }
  }
}

massive_sync_vacuum::massive_sync_vacuum( std::string db_url, appbase::application& app, std::shared_ptr< insert_autovacuum_restorer > restorer, settings vacuum_settings )
  : _db_url( std::move( db_url ) )
  , _app( app )
  , _restorer( std::move( restorer ) )
  , _settings( vacuum_settings )
{
  _restorer->stop_retrying();
  const auto locked = exec_hived_api( _db_url, _app, insert_autovacuum_query( "disable_insert_autovacuum_of_irreversible" ), "Disable insert autovacuum of irreversible tables" );
  for ( const auto& t : locked )
    wlog( "Insert autovacuum of ${t} stays on during this massive sync: its lock was not granted within ${ms} ms; held by ${h}",
      ( "t", t.table )( "ms", insert_autovacuum_restorer::LOCK_TIMEOUT.count() )( "h", t.lock_holders ) );
  ilog( "Insert autovacuum of the irreversible tables is off: hived vacuums them itself during the massive sync" );
  _thread = std::thread( [this]{ run(); } );
}

massive_sync_vacuum::~massive_sync_vacuum()
{
  stop();
}

void massive_sync_vacuum::on_batch_dumped( uint32_t block_num )
{
  {
    std::lock_guard< std::mutex > lock( _mutex );
    _dumped_block_num = block_num;
    _requested = true;
  }
  _cv.notify_one();
}

void massive_sync_vacuum::finish()
{
  stop();

  if ( !_app.is_interrupt_request() )
  {
    try
    {
      connect_if_needed();
      vacuum( _dumped_block_num, true );
    }
    catch ( const std::exception& e )
    {
      elog( "The last vacuum of the massive sync failed: ${e}; insert autovacuum, back on now, covers what it left", ( "e", e.what() ) );
    }
    drop_connection();
  }

  if ( _restorer->restore() )
    ilog( "Insert autovacuum of the irreversible tables is back on" );
}

void massive_sync_vacuum::stop()
{
  {
    std::lock_guard< std::mutex > lock( _mutex );
    if ( _stopping )
      return;
    _stopping = true;
    if ( _conn )
    {
      try
      {
        _conn->cancel_query();
      }
      catch ( const std::exception& e )
      {
        wlog( "Could not cancel the massive sync vacuum in progress: ${e}; stopping waits for it", ( "e", e.what() ) );
      }
    }
  }
  _cv.notify_one();
  _thread.join();
}

void massive_sync_vacuum::run()
{
  fc::set_thread_name( "sql[vacuum]" );
  fc::thread::current().set_name( "sql[vacuum]" );
  for ( ;; )
  {
    uint32_t block_num = 0;
    {
      std::unique_lock< std::mutex > lock( _mutex );
      _cv.wait( lock, [this]{ return _requested || _stopping; } );
      if ( _stopping )
        return;
      _requested = false;
      block_num = _dumped_block_num;
    }

    try
    {
      connect_if_needed();
      vacuum( block_num, false );
    }
    catch ( const std::exception& e )
    {
      drop_connection();
      std::lock_guard< std::mutex > lock( _mutex );
      if ( !_stopping )
        elog( "Massive sync vacuum up to block ${b} failed: ${e}; the next pass covers its span", ( "b", block_num )( "e", e.what() ) );
    }
  }
}

void massive_sync_vacuum::connect_if_needed()
{
  if ( _conn )
    return;
  auto conn = std::make_unique< pqxx::connection >( _db_url );
  std::lock_guard< std::mutex > lock( _mutex );
  _conn = std::move( conn );
}

void massive_sync_vacuum::drop_connection()
{
  std::unique_ptr< pqxx::connection > conn;
  {
    std::lock_guard< std::mutex > lock( _mutex );
    conn = std::move( _conn );
  }
}

void massive_sync_vacuum::vacuum( uint32_t block_num, bool whatever_the_span )
{
  pqxx::nontransaction tx( *_conn );

  if ( _span_pages == 0 )
  {
    const pqxx::row pg_settings = tx.exec(
      "SELECT pg_size_bytes( current_setting( 'shared_buffers' ) ) AS shared_buffers, current_setting( 'block_size' )::BIGINT AS block_size"
    )[ 0 ];
    _block_size = pg_settings[ "block_size" ].as< int64_t >();
    constexpr int64_t MB = 1024 * 1024;
    // A set span is a whole number of MB, so at least 1 MB.
    if ( _settings.span_mb > 0 )
      _span_pages = _settings.span_mb * MB / _block_size;
    else
      _span_pages = pg_settings[ "shared_buffers" ].as< int64_t >() / _block_size / PASS_SPAN_FRACTION;
    ilog( "Massive sync vacuum passes run every ${p} pages (${mb} MB) the tables grow, ${src}",
      ( "p", _span_pages )( "mb", _span_pages * _block_size / MB )
      ( "src", _settings.span_mb > 0 ? "span set by psql-massive-sync-vacuum-span-mb" : "span taken from shared_buffers" ) );
  }

  std::vector< std::string > commands;
  int64_t pages = 0;
  for ( const auto& row : tx.exec( "SELECT vacuum_cmd, heap_pages FROM hive.massive_sync_vacuums()" ) )
  {
    commands.push_back( row[ "vacuum_cmd" ].as< std::string >() );
    pages += row[ "heap_pages" ].as< int64_t >();
  }

  const int64_t span = pages - _pages_at_last_pass;
  if ( !whatever_the_span && span < _span_pages )
    return;

  const auto start = fc::time_point::now();
  // A table skipped because it stayed locked is covered by the next pass.
  for ( const auto& command : commands )
    vacuum_unless_locked( tx, command, PASS_LOCK_TIMEOUT );
  _pages_at_last_pass = pages;

  ilog( "PROFILE: Massive sync vacuum up to block ${b}: span ${span} pages (${mb} MB) of ${total} pages, ${t} s",
    ( "b", block_num )( "span", span )( "mb", span * _block_size / ( 1024 * 1024 ) )( "total", pages )
    ( "t", ( fc::time_point::now() - start ).count() / 1'000'000.0 ) );
}

} } } // namespace hive::plugins::sql_serializer
