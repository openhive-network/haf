#include <boost/test/unit_test.hpp>

#include <hive/chain/detail/state/account_object_multiindex.hpp>
#include <hive/plugins/sql_serializer/sql_serializer_objects.hpp>

#include <chainbase/chainbase.hpp>

#include <boost/filesystem.hpp>

#include <cstdint>
#include <map>
#include <string>
#include <vector>

using hive::chain::account_index;
using hive::chain::account_object;
using hive::plugins::sql_serializer::account_ops_seq_index;
using hive::plugins::sql_serializer::account_ops_seq_object;
using hive::plugins::sql_serializer::by_id_hash;

namespace {

  struct state_fixture
  {
    state_fixture()
      : _dir( boost::filesystem::temp_directory_path() / boost::filesystem::unique_path() )
    {
      boost::filesystem::create_directories( _dir );
      db.open( _dir, 0, 64 * 1024 * 1024 );
      db.add_index< account_index >();
      db.add_index< account_ops_seq_index >();
    }

    ~state_fixture()
    {
      db.close();
      boost::filesystem::remove_all( _dir );
    }

    /// Creates an account and its counter, as accounts_collector::on_new_account does.
    const account_ops_seq_object& create_account( const std::string& name )
    {
      const auto& account = db.create< account_object >( hive::protocol::account_name_type( name ), fc::time_point_sec() );
      return db.create< account_ops_seq_object >( account );
    }

    const account_ops_seq_object* find_counter( uint32_t account_id ) const
    {
      return db.find< account_ops_seq_object, by_id_hash >( account_ops_seq_object::id_type( account_id ) );
    }

    void count_operation( uint32_t account_id )
    {
      db.modify( *find_counter( account_id ), []( account_ops_seq_object& o ){ o.operation_count++; } );
    }

    const auto& hashed_index() const
    {
      return db.get_index< account_ops_seq_index, by_id_hash >();
    }

    std::map< uint32_t, uint32_t > counts() const
    {
      std::map< uint32_t, uint32_t > result;
      for( const auto& o : db.get_index< account_ops_seq_index, hive::chain::by_id >() )
        result.emplace( o.get_id().get_value(), o.operation_count );
      return result;
    }

    boost::filesystem::path _dir;
    chainbase::database db;
  };

}

BOOST_FIXTURE_TEST_SUITE( account_ops_seq_tests, state_fixture )

BOOST_AUTO_TEST_CASE( counter_is_found_by_account_id )
{
  for( int i = 0; i < 100; ++i )
  {
    const auto& counter = create_account( "account" + std::to_string( i ) );
    BOOST_REQUIRE_EQUAL( counter.get_id().get_value(), static_cast< uint32_t >( i ) );
  }

  for( uint32_t id = 0; id < 100; ++id )
    for( uint32_t n = 0; n <= id % 5; ++n )
      count_operation( id );

  for( uint32_t id = 0; id < 100; ++id )
  {
    const account_ops_seq_object* counter = find_counter( id );
    BOOST_REQUIRE( counter != nullptr );
    BOOST_REQUIRE_EQUAL( counter->get_id().get_value(), id );
    BOOST_REQUIRE_EQUAL( counter->operation_count, id % 5 + 1 );
  }
  BOOST_REQUIRE( find_counter( 100 ) == nullptr );

  // the ordered by_id index the snapshot dumper iterates holds the same objects, in id order
  const auto& by_id = db.get_index< account_ops_seq_index, hive::chain::by_id >();
  BOOST_REQUIRE_EQUAL( by_id.size(), 100u );
  BOOST_REQUIRE_EQUAL( hashed_index().size(), 100u );
  uint32_t expected_id = 0;
  for( const auto& counter : by_id )
  {
    BOOST_REQUIRE_EQUAL( counter.get_id().get_value(), expected_id++ );
    BOOST_REQUIRE( &counter == find_counter( counter.get_id().get_value() ) );
  }
}

BOOST_AUTO_TEST_CASE( undone_block_restores_operation_counts )
{
  for( int i = 0; i < 50; ++i )
  {
    create_account( "account" + std::to_string( i ) );
    count_operation( i );
  }
  db.start_undo_session().push();
  const auto counts_before = counts();
  const size_t initial_bucket_count = hashed_index().bucket_count();

  {
    auto block = db.start_undo_session();

    for( uint32_t id = 0; id < 50; id += 3 )
    {
      count_operation( id );
      count_operation( id );
    }

    // enough new accounts that the hashed index reallocates its bucket array inside the undo session
    std::vector< uint32_t > new_ids;
    for( int i = 0; i < 4000; ++i )
    {
      new_ids.push_back( create_account( "created" + std::to_string( i ) ).get_id().get_value() );
      count_operation( new_ids.back() );
    }
    BOOST_REQUIRE_GT( hashed_index().bucket_count(), initial_bucket_count );
    for( uint32_t id : new_ids )
      BOOST_REQUIRE_EQUAL( find_counter( id )->operation_count, 1u );
    BOOST_REQUIRE_EQUAL( find_counter( 3 )->operation_count, counts_before.at( 3 ) + 2 );

    block.undo();
  }

  BOOST_REQUIRE( counts() == counts_before );
  BOOST_REQUIRE_EQUAL( hashed_index().size(), counts_before.size() );
  for( const auto& [ id, count ] : counts_before )
  {
    const account_ops_seq_object* counter = find_counter( id );
    BOOST_REQUIRE( counter != nullptr );
    BOOST_REQUIRE_EQUAL( counter->operation_count, count );
  }
  BOOST_REQUIRE( find_counter( 50 ) == nullptr );
}

BOOST_AUTO_TEST_CASE( pushed_block_keeps_operation_counts )
{
  for( int i = 0; i < 10; ++i )
    create_account( "account" + std::to_string( i ) );

  {
    auto block = db.start_undo_session();
    count_operation( 4 );
    count_operation( 4 );
    create_account( "created" );
    count_operation( 10 );
    block.push();
  }

  BOOST_REQUIRE_EQUAL( find_counter( 4 )->operation_count, 2u );
  BOOST_REQUIRE_EQUAL( find_counter( 10 )->operation_count, 1u );
  BOOST_REQUIRE_EQUAL( find_counter( 0 )->operation_count, 0u );
}

BOOST_AUTO_TEST_SUITE_END()
