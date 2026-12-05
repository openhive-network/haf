#include <cstdint>
#include <hive/plugins/sql_serializer/vacuum_cleaner.h>

#include <transactions_controller/transaction_controllers.hpp>

#include <fc/log/logger.hpp>
#include <fc/time.hpp>

#include <exception>

namespace hive { namespace plugins { namespace sql_serializer {

namespace {

const std::string LOCK_NOT_AVAILABLE = "55P03";

} // namespace

// A VACUUM waiting for its lock queues every later session touching the table behind it,
// and applications keep transactions open on the tables hived vacuums.
bool vacuum_unless_locked( pqxx::nontransaction& tx, const std::string& vacuum_command, std::chrono::milliseconds lock_timeout )
{
  tx.exec( "SET lock_timeout = " + std::to_string( lock_timeout.count() ) );
  try
  {
    tx.exec( vacuum_command );
  }
  catch ( const pqxx::sql_error& e )
  {
    tx.exec( "RESET lock_timeout" );
    if ( e.sqlstate() == LOCK_NOT_AVAILABLE )
    {
      wlog( "Skipped ${cmd}: its table stayed locked for ${t} ms; it will be retried later", ( "cmd", vacuum_command )( "t", lock_timeout.count() ) );
      return false;
    }
    throw;
  }
  tx.exec( "RESET lock_timeout" );
  return true;
}

vacuum_cleaner::vacuum_cleaner( std::string db_url )
  : _db_url( std::move( db_url ) )
{
}

void vacuum_cleaner::vacuum( bool is_pruning_enabled, uint32_t block_num )
{
  if ( block_num % 100'000 == 0 )
    vacuum_unless_database_recovering( "SELECT hive.get_vacuum_periodic_commands() as vacuum_cmd;", "periodic" );

  // At prune intervals (every 500k blocks), rewrite the pruned tables to return their space.
  if ( is_pruning_enabled && block_num % 500'000 == 0 )
    vacuum_unless_database_recovering( "SELECT hive.get_vacuum_full_prune_commands() as vacuum_cmd;", "prune" );
}

// Runs on the block-applying thread, which waiting out a recovery would stall for up to psql-recovery-wait;
// a skipped vacuum runs again at the next interval.
void vacuum_cleaner::vacuum_unless_database_recovering( const std::string& query, const char* kind )
{
  std::string failure;
  std::exception_ptr error;
  try
  {
    execute_vacuum_commands( query );
  }
  catch ( const pqxx::failure& e )
  {
    failure = e.what();
    error = std::current_exception();
  }
  catch ( const std::exception& e )
  {
    elog( "Error while checking for ${kind} vacuum requests: ${e}", ( "kind", kind )( "e", e.what() ) );
    throw;
  }
  if ( !error )
    return;

  if ( transaction_controllers::recovery_wait().count() > 0 && is_database_recovering( failure ) )
  {
    wlog( "Skipped the ${kind} vacuum: PostgreSQL is starting up or recovering (${e}); it will be retried at the next interval",
          ( "kind", kind )( "e", failure ) );
    return;
  }
  elog( "Error while checking for ${kind} vacuum requests: ${e}", ( "kind", kind )( "e", failure ) );
  std::rethrow_exception( error );
}

// A crash of another backend ends the vacuum's session before PostgreSQL starts refusing connections,
// so a failure that does not say the server is recovering is checked with a new connection.
bool vacuum_cleaner::is_database_recovering( const std::string& failure ) const
{
  if ( transaction_controllers::is_database_recovering( failure ) )
    return true;
  try
  {
    pqxx::connection probe( _db_url );
  }
  catch ( const pqxx::broken_connection& e )
  {
    return transaction_controllers::is_database_recovering( e.what() );
  }
  return false;
}

void vacuum_cleaner::execute_vacuum_commands( const std::string& query )
{
  pqxx::connection conn( _db_url );
  pqxx::nontransaction tx( conn );

  pqxx::result data = tx.exec( query );
  for ( const auto& record : data )
  {
    std::string vacuum_command = record["vacuum_cmd"].as<std::string>();
    auto start_time = fc::time_point::now();
    if ( !vacuum_unless_locked( tx, vacuum_command ) )
      continue;
    auto end_time = fc::time_point::now();
    fc::microseconds vacuum_duration = end_time - start_time;
    ilog( "${cmd} in ${duration} ms", ( "cmd", vacuum_command )( "duration", vacuum_duration.count() / 1000 ) );
  }
}

} } } // namespace hive::plugins::sql_serializer
