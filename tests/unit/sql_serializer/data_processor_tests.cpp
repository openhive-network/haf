#include <boost/test/unit_test.hpp>

#include <hive/plugins/sql_serializer/data_processor.hpp>
#include <hive/plugins/sql_serializer/block_num_rendezvous_trigger.hpp>
#include <hive/plugins/sql_serializer/exit_codes.hpp>

#include <hive/utilities/failure_exit.hpp>

#include <appbase/application.hpp>

#include <fc/exception/exception.hpp>

#include <pqxx/pqxx>

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <deque>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <vector>

using hive::plugins::sql_serializer::data_processor;
using hive::plugins::sql_serializer::block_num_rendezvous_trigger;
using hive::plugins::sql_serializer::SYNC_FAILED_EXIT_CODE;
using hive::utilities::get_requested_failure_exit_code;

namespace {
  using namespace std::chrono_literals;

  struct numbered_chunk : data_processor::data_chunk
  {
    explicit numbered_chunk( uint32_t number ) : _number( number ) {}
    const uint32_t _number;
  };

  /// A processor whose processing thread stays inside the first chunk until release() is called.
  struct gated_processor
  {
    gated_processor()
      : _released( _release.get_future().share() )
      , _rendezvous( std::make_shared< block_num_rendezvous_trigger >( 1, [this]( uint32_t block_num ) {
          std::lock_guard< std::mutex > lk( _mtx );
          _reported.push_back( block_num );
        } ) )
      , _processor( "test data processor", "test", [this]( const data_processor::data_chunk_ptr& chunk ) {
          _first_chunk_started.set_value_once();
          _released.wait();
          const uint32_t number = static_cast< const numbered_chunk& >( *chunk )._number;
          if ( number == _failing_number )
            _fail();
          if ( number == _cancelled_number )
            throw pqxx::sql_error( "canceling statement due to user request", "SELECT 1", "57014" );
          std::lock_guard< std::mutex > lk( _mtx );
          _processed.push_back( number );
          return data_processor::data_processing_status();
        }, _rendezvous, _app )
    {}

    /// Lets a failed check end the test instead of leaving the processing or a trigger thread blocked.
    ~gated_processor()
    {
      release();
      _processor.join();
    }

    std::future< void >& trigger_async( uint32_t number )
    {
      _triggers.push_back( std::async( std::launch::async, [this, number] {
        _processor.trigger( std::make_unique< numbered_chunk >( number ), number );
      } ) );
      return _triggers.back();
    }

    std::future< void >& report_empty_async( uint32_t number )
    {
      _triggers.push_back( std::async( std::launch::async, [this, number] {
        _processor.only_report_batch_finished( number );
      } ) );
      return _triggers.back();
    }

    void wait_until_first_chunk_is_processing()
    {
      BOOST_REQUIRE( _first_chunk_started.future.wait_for( 10s ) == std::future_status::ready );
    }

    void release() { std::call_once( _release_flag, [this] { _release.set_value(); } ); }

    std::vector< uint32_t > processed() { std::lock_guard< std::mutex > lk( _mtx ); return _processed; }
    std::vector< uint32_t > reported() { std::lock_guard< std::mutex > lk( _mtx ); return _reported; }

    struct once_signal
    {
      std::promise< void > promise;
      std::future< void > future = promise.get_future();
      std::once_flag flag;
      void set_value_once() { std::call_once( flag, [this] { promise.set_value(); } ); }
    };

    uint32_t _failing_number = 0;
    std::function< void() > _fail = [] { throw std::runtime_error( "simulated processing failure" ); };
    uint32_t _cancelled_number = 0;
    std::mutex _mtx;
    std::vector< uint32_t > _processed;
    std::vector< uint32_t > _reported;
    once_signal _first_chunk_started;
    std::promise< void > _release;
    std::once_flag _release_flag;
    std::shared_future< void > _released;
    std::shared_ptr< block_num_rendezvous_trigger > _rendezvous;
    appbase::application _app;
    data_processor _processor;
    std::deque< std::future< void > > _triggers;
  };

  /// Fails the processing with failure and expects join() to rethrow it as an Exception.
  template< typename Exception >
  void check_exit_code_of_failure( std::function< void() > failure, bool stopping, int expected_exit_code )
  {
    gated_processor p;
    p._failing_number = 1;
    p._fail = std::move( failure );

    BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
    p.wait_until_first_chunk_is_processing();
    if ( stopping )
      p._app.generate_interrupt_request();

    p.release();
    BOOST_CHECK_THROW( p._processor.join(), Exception );
    BOOST_CHECK( p._app.is_interrupt_request() );
    BOOST_CHECK_EQUAL( get_requested_failure_exit_code( p._app ), expected_exit_code );
  }

  template< typename Exception >
  void check_failure_counts_only_before_stop( const std::function< void() >& failure )
  {
    check_exit_code_of_failure< Exception >( failure, false, SYNC_FAILED_EXIT_CODE );
    check_exit_code_of_failure< Exception >( failure, true, 0 );
  }
}

BOOST_AUTO_TEST_SUITE( data_processor_tests )

BOOST_AUTO_TEST_CASE( trigger_returns_while_previous_batches_are_still_processed )
{
  gated_processor p;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();

  BOOST_CHECK( p.trigger_async( 2 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_CHECK( p.trigger_async( 3 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_CHECK( p.processed().empty() );

  p.release();
  p._processor.complete_data_processing();

  const std::vector< uint32_t > expected{ 1, 2, 3 };
  const auto processed = p.processed();
  const auto reported = p.reported();
  BOOST_CHECK_EQUAL_COLLECTIONS( processed.begin(), processed.end(), expected.begin(), expected.end() );
  BOOST_CHECK_EQUAL_COLLECTIONS( reported.begin(), reported.end(), expected.begin(), expected.end() );
}

BOOST_AUTO_TEST_CASE( trigger_waits_when_queue_is_full )
{
  gated_processor p;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  BOOST_REQUIRE( p.trigger_async( 2 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_REQUIRE( p.trigger_async( 3 ).wait_for( 10s ) == std::future_status::ready );

  auto& fourth = p.trigger_async( 4 );
  BOOST_CHECK( fourth.wait_for( 200ms ) == std::future_status::timeout );

  p.release();
  BOOST_CHECK( fourth.wait_for( 10s ) == std::future_status::ready );
  p._processor.complete_data_processing();

  const std::vector< uint32_t > expected{ 1, 2, 3, 4 };
  const auto processed = p.processed();
  BOOST_CHECK_EQUAL_COLLECTIONS( processed.begin(), processed.end(), expected.begin(), expected.end() );
}

BOOST_AUTO_TEST_CASE( join_processes_already_queued_chunks )
{
  gated_processor p;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  BOOST_REQUIRE( p.trigger_async( 2 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_REQUIRE( p.trigger_async( 3 ).wait_for( 10s ) == std::future_status::ready );

  auto joined = std::async( std::launch::async, [&p] { p._processor.join(); } );
  BOOST_CHECK( joined.wait_for( 200ms ) == std::future_status::timeout );

  p.release();
  BOOST_REQUIRE( joined.wait_for( 10s ) == std::future_status::ready );

  const std::vector< uint32_t > expected{ 1, 2, 3 };
  const auto reported = p.reported();
  BOOST_CHECK_EQUAL_COLLECTIONS( reported.begin(), reported.end(), expected.begin(), expected.end() );
}

BOOST_AUTO_TEST_CASE( empty_batch_is_reported_after_the_batches_queued_before_it )
{
  gated_processor p;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  BOOST_REQUIRE( p.report_empty_async( 2 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_REQUIRE( p.trigger_async( 3 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_CHECK( p.reported().empty() );

  p.release();
  p._processor.complete_data_processing();

  const std::vector< uint32_t > expected_processed{ 1, 3 };
  const std::vector< uint32_t > expected_reported{ 1, 2, 3 };
  const auto processed = p.processed();
  const auto reported = p.reported();
  BOOST_CHECK_EQUAL_COLLECTIONS( processed.begin(), processed.end(), expected_processed.begin(), expected_processed.end() );
  BOOST_CHECK_EQUAL_COLLECTIONS( reported.begin(), reported.end(), expected_reported.begin(), expected_reported.end() );
}

BOOST_AUTO_TEST_CASE( batches_of_a_failed_processor_are_not_reported )
{
  gated_processor p;
  p._failing_number = 1;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  BOOST_REQUIRE( p.trigger_async( 2 ).wait_for( 10s ) == std::future_status::ready );

  p.release();
  BOOST_CHECK_THROW( p._processor.join(), std::runtime_error );
  BOOST_CHECK( p._app.is_interrupt_request() );
  BOOST_CHECK_EQUAL( get_requested_failure_exit_code( p._app ), SYNC_FAILED_EXIT_CODE );

  BOOST_CHECK( p.trigger_async( 3 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_CHECK( p.report_empty_async( 4 ).wait_for( 10s ) == std::future_status::ready );

  BOOST_CHECK( p.processed().empty() );
  BOOST_CHECK( p.reported().empty() );
}

BOOST_AUTO_TEST_CASE( query_cancelled_while_running_is_a_failure )
{
  gated_processor p;
  p._cancelled_number = 1;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();

  p.release();
  BOOST_CHECK_NO_THROW( p._processor.join() );
  BOOST_CHECK( p._app.is_interrupt_request() );
  BOOST_CHECK_EQUAL( get_requested_failure_exit_code( p._app ), SYNC_FAILED_EXIT_CODE );
}

BOOST_AUTO_TEST_CASE( query_cancelled_while_stopping_is_no_failure )
{
  gated_processor p;
  p._cancelled_number = 1;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  p._app.generate_interrupt_request();

  p.release();
  BOOST_CHECK_NO_THROW( p._processor.join() );
  BOOST_CHECK_EQUAL( get_requested_failure_exit_code( p._app ), 0 );
}

/// The sort of the index restore runs on libpq, which reports its cancelled query as a runtime_error without the sqlstate.
BOOST_AUTO_TEST_CASE( std_exception_is_a_failure_only_before_the_stop )
{
  check_failure_counts_only_before_stop< std::runtime_error >( [] {
    throw std::runtime_error( "Sorting range 0 of hafd.account_operations failed: ERROR:  canceling statement due to user request" );
  } );
}

BOOST_AUTO_TEST_CASE( sql_error_is_a_failure_only_before_the_stop )
{
  check_failure_counts_only_before_stop< pqxx::sql_error >( [] {
    throw pqxx::sql_error( "current transaction is aborted", "SELECT 1", "25P02" );
  } );
}

BOOST_AUTO_TEST_CASE( pqxx_failure_is_a_failure_only_before_the_stop )
{
  check_failure_counts_only_before_stop< pqxx::broken_connection >( [] {
    throw pqxx::broken_connection( "lost connection" );
  } );
}

BOOST_AUTO_TEST_CASE( fc_exception_is_a_failure_only_before_the_stop )
{
  check_failure_counts_only_before_stop< fc::exception >( [] {
    FC_THROW( "simulated fc failure" );
  } );
}

BOOST_AUTO_TEST_CASE( unknown_exception_is_a_failure_only_before_the_stop )
{
  check_failure_counts_only_before_stop< int >( [] { throw 1; } );
}

BOOST_AUTO_TEST_CASE( cancelled_processor_reports_each_batch_at_most_once )
{
  gated_processor p;

  BOOST_REQUIRE( p.trigger_async( 1 ).wait_for( 10s ) == std::future_status::ready );
  p.wait_until_first_chunk_is_processing();
  BOOST_REQUIRE( p.trigger_async( 2 ).wait_for( 10s ) == std::future_status::ready );
  BOOST_REQUIRE( p.report_empty_async( 3 ).wait_for( 10s ) == std::future_status::ready );
  auto& dropped = p.trigger_async( 4 );
  BOOST_REQUIRE( dropped.wait_for( 200ms ) == std::future_status::timeout );

  auto cancelled = std::async( std::launch::async, [&p] { p._processor.cancel(); } );
  BOOST_REQUIRE( dropped.wait_for( 10s ) == std::future_status::ready );

  p.release();
  BOOST_REQUIRE( cancelled.wait_for( 10s ) == std::future_status::ready );
  cancelled.get();

  const auto processed = p.processed();
  const auto reported = p.reported();
  BOOST_CHECK_EQUAL( std::count( reported.begin(), reported.end(), 1u ), 1 );
  for ( uint32_t number : { 2u, 3u } )
    BOOST_CHECK_LE( std::count( reported.begin(), reported.end(), number ), 1 );
  BOOST_CHECK_EQUAL( std::count( reported.begin(), reported.end(), 4u ), 0 );
  for ( uint32_t number : processed )
    BOOST_CHECK_EQUAL( std::count( reported.begin(), reported.end(), number ), 1 );
}

BOOST_AUTO_TEST_SUITE_END()
