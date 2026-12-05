#include <hive/plugins/sql_serializer/account_operations_recluster.hpp>

#include <fc/log/logger.hpp>
#include <fc/thread/thread.hpp>

#include <algorithm>
#include <exception>

namespace hive { namespace plugins { namespace sql_serializer {

uint32_t account_operations_recluster_settings::default_max_concurrent()
{
  return std::max( 1u, std::thread::hardware_concurrency() / 4 );
}

bool recluster_schedule::is_lagging( const std::optional< std::chrono::seconds >& lag ) const
{
  return !lag || *lag > _settings.max_lag;
}

std::vector< recluster_schedule::candidate > recluster_schedule::to_start(
  const std::vector< candidate >& candidates, const std::set< std::string >& running,
  const std::optional< std::chrono::seconds >& lag, fc::time_point now ) const
{
  std::vector< candidate > result;
  if ( !_settings.is_enabled() || is_lagging( lag ) || running.size() >= _settings.max_concurrent )
    return result;
  const std::size_t free_slots = _settings.max_concurrent - running.size();
  for ( const candidate& c : candidates )
  {
    if ( result.size() == free_slots )
      break;
    if ( running.count( c.partition ) )
      continue;
    const auto retry = _retries.find( c.partition );
    if ( retry != _retries.end() && now < retry->second.not_before )
      continue;
    result.push_back( c );
  }
  return result;
}

uint32_t recluster_schedule::skipped( const std::string& partition, fc::time_point now )
{
  retry& r = _retries[ partition ];
  ++r.skips;
  std::chrono::seconds delay = FIRST_RETRY_DELAY;
  for ( uint32_t i = 1; i < r.skips && delay < MAX_RETRY_DELAY; ++i )
    delay *= 2;
  r.not_before = now + fc::seconds( std::min( delay, MAX_RETRY_DELAY ).count() );
  return r.skips;
}

void recluster_schedule::clustered( const std::string& partition )
{
  _retries.erase( partition );
}

namespace {

// hive.irreversible_head_age() in whole seconds, none when HAF has no block yet
std::optional< std::chrono::seconds > irreversible_head_age( pqxx::nontransaction& tx )
{
  const pqxx::row r = tx.exec( "SELECT EXTRACT( EPOCH FROM hive.irreversible_head_age() )::BIGINT AS lag" )[ 0 ];
  if ( r[ "lag" ].is_null() )
    return std::nullopt;
  return std::chrono::seconds( r[ "lag" ].as< int64_t >() );
}

int64_t tail_percent( const recluster_schedule::candidate& c )
{
  return c.ordered_rows > 0 ? c.tail_rows * 100 / c.ordered_rows : 0;
}

} // namespace

account_operations_recluster::account_operations_recluster( std::string db_url, const account_operations_recluster_settings& settings )
  : _db_url( std::move( db_url ) )
  , _settings( settings )
  , _schedule( settings )
  , _state( std::make_shared< shared_state >() )
{
}

account_operations_recluster::~account_operations_recluster()
{
  const bool unwinding = std::uncaught_exceptions() > 0;
  for ( auto& [ partition, thread ] : _threads )
  {
    if ( !thread.joinable() )
      continue;
    if ( unwinding )
    {
      wlog( "Leaving the CLUSTER of ${p} running in the background.", ( "p", partition ) );
      thread.detach();
    }
    else
      thread.join();
  }
}

void account_operations_recluster::join_finished()
{
  std::vector< outcome > finished;
  {
    std::lock_guard g( _state->mtx );
    finished.swap( _state->finished );
  }
  for ( const outcome& o : finished )
  {
    auto it = _threads.find( o.partition );
    if ( it != _threads.end() )
    {
      if ( it->second.joinable() )
        it->second.join();
      _threads.erase( it );
    }
    if ( o.clustered )
    {
      _schedule.clustered( o.partition );
      continue;
    }
    // a failing partition is retried ever less often too
    const uint32_t skips = _schedule.skipped( o.partition, fc::time_point::now() );
    if ( !o.failed )
      ilog( "CLUSTER of ${p} skipped ${n} times in a row: it got no lock within ${t} ms; retried later.",
        ( "p", o.partition )( "n", skips )( "t", _settings.lock_timeout.count() ) );
  }
}

void account_operations_recluster::log_lag( const std::optional< std::chrono::seconds >& lag )
{
  const bool lagging = _schedule.is_lagging( lag );
  if ( lagging && !_was_lagging )
    ilog( "Holding back CLUSTERs of hafd.account_operations partitions: HAF's irreversible head is ${a} s old, over psql-account-operations-recluster-max-lag ${m} s.",
      ( "a", lag ? std::to_string( lag->count() ) : std::string( "unknown" ) )( "m", _settings.max_lag.count() ) );
  else if ( !lagging && _was_lagging )
    ilog( "HAF's irreversible head is ${a} s old again: CLUSTERs of hafd.account_operations partitions may start.", ( "a", lag->count() ) );
  _was_lagging = lagging;
}

void account_operations_recluster::poll( pqxx::nontransaction& tx )
{
  join_finished();
  if ( !_settings.is_enabled() )
    return;

  const std::optional< std::chrono::seconds > lag = irreversible_head_age( tx );
  log_lag( lag );
  std::set< std::string > running;
  for ( const auto& [ partition, thread ] : _threads )
    running.insert( partition );
  if ( _schedule.is_lagging( lag ) || running.size() >= _settings.max_concurrent )
    return;

  std::vector< recluster_schedule::candidate > candidates;
  for ( const pqxx::row& r : tx.exec_params(
          "SELECT relid::TEXT AS partition, tail_rows, ordered_rows FROM hive.account_operations_partitions_to_cluster( $1::FLOAT8, $2::BIGINT )",
          _settings.min_tail_percent, static_cast< int64_t >( _settings.min_tail_rows ) ) )
    candidates.push_back( { r[ "partition" ].as< std::string >(), r[ "tail_rows" ].as< int64_t >(), r[ "ordered_rows" ].as< int64_t >() } );

  for ( const recluster_schedule::candidate& c : _schedule.to_start( candidates, running, lag, fc::time_point::now() ) )
  {
    ilog( "Clustering ${p}: ${t} rows inserted since it was ordered, ${pc}% of its ${r} rows; ${n} of at most ${m} CLUSTERs of hafd.account_operations partitions running",
      ( "p", c.partition )( "t", c.tail_rows )( "pc", tail_percent( c ) )( "r", c.ordered_rows )( "n", running.size() + 1 )( "m", _settings.max_concurrent ) );
    running.insert( c.partition );
    _threads[ c.partition ] = std::thread( [ state = _state, db_url = _db_url, partition = c.partition, lock_timeout = _settings.lock_timeout ]()
    {
      fc::set_thread_name( "haf_recluster" );
      fc::thread::current().set_name( "haf_recluster" );
      outcome result{ partition, false, false };
      const fc::time_point start = fc::time_point::now();
      try
      {
        pqxx::connection conn( db_url );
        pqxx::nontransaction cluster_tx( conn );
        result.clustered = cluster_tx.exec_params(
          "SELECT hive.cluster_account_operations_partition( $1::REGCLASS, $2::BIGINT * interval '1 millisecond' ) AS clustered",
          partition, static_cast< int64_t >( lock_timeout.count() ) )[ 0 ][ "clustered" ].as< bool >();
        if ( result.clustered )
          ilog( "Clustered ${p} in ${s} s", ( "p", partition )( "s", ( fc::time_point::now() - start ).count() / 1'000'000.0 ) );
      }
      catch ( const std::exception& e )
      {
        result.failed = true;
        elog( "CLUSTER of ${p} failed after ${s} s: ${e}", ( "p", partition )( "s", ( fc::time_point::now() - start ).to_seconds() )( "e", e.what() ) );
      }
      std::lock_guard g( state->mtx );
      state->finished.push_back( result );
    } );
  }
}

} } } // namespace hive::plugins::sql_serializer
