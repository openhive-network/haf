#include <boost/test/unit_test.hpp>

#include <hive/plugins/sql_serializer/account_operations_recluster.hpp>

#include <chrono>
#include <optional>
#include <set>
#include <string>
#include <vector>

using hive::plugins::sql_serializer::account_operations_recluster_settings;
using hive::plugins::sql_serializer::recluster_schedule;

namespace {

account_operations_recluster_settings with_cap( uint32_t max_concurrent )
{
  account_operations_recluster_settings s;
  s.max_concurrent = max_concurrent;
  s.max_lag = std::chrono::seconds( 60 );
  return s;
}

std::vector< recluster_schedule::candidate > candidates( std::initializer_list< std::string > partitions )
{
  std::vector< recluster_schedule::candidate > result;
  int64_t tail = 1'000'000 * static_cast< int64_t >( partitions.size() );
  for ( const std::string& p : partitions )
    result.push_back( { p, tail--, 10'000'000 } );
  return result;
}

std::vector< std::string > names( const std::vector< recluster_schedule::candidate >& started )
{
  std::vector< std::string > result;
  for ( const auto& c : started )
    result.push_back( c.partition );
  return result;
}

const std::optional< std::chrono::seconds > live{ std::chrono::seconds( 3 ) };
const fc::time_point now = fc::time_point::now();

} // namespace

BOOST_AUTO_TEST_SUITE( account_operations_recluster_tests )

BOOST_AUTO_TEST_CASE( starts_the_longest_tails_up_to_the_cap_left_by_those_running )
{
  const recluster_schedule schedule( with_cap( 3 ) );
  const auto all = candidates( { "hafd.account_operations_p1", "hafd.account_operations_p2", "hafd.account_operations_p3", "hafd.account_operations_p4" } );

  const auto first = names( schedule.to_start( all, {}, live, now ) );
  BOOST_CHECK( ( first == std::vector< std::string >{ "hafd.account_operations_p1", "hafd.account_operations_p2", "hafd.account_operations_p3" } ) );

  // p1 is still running, so only two more start, and p1 is not started again
  const auto next = names( schedule.to_start( all, { "hafd.account_operations_p1", "hafd.account_operations_p9" }, live, now ) );
  BOOST_CHECK( ( next == std::vector< std::string >{ "hafd.account_operations_p2" } ) );

  BOOST_CHECK( schedule.to_start( all, { "a", "b", "c" }, live, now ).empty() );
}

BOOST_AUTO_TEST_CASE( starts_nothing_while_hived_lags_or_when_disabled )
{
  const recluster_schedule schedule( with_cap( 8 ) );
  const auto all = candidates( { "hafd.account_operations_p1" } );

  BOOST_CHECK( schedule.to_start( all, {}, std::chrono::seconds( 61 ), now ).empty() );
  BOOST_CHECK( schedule.to_start( all, {}, std::nullopt, now ).empty() );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, std::chrono::seconds( 60 ), now ).size(), 1u );

  const recluster_schedule disabled( with_cap( 0 ) );
  BOOST_CHECK( disabled.to_start( all, {}, live, now ).empty() );
}

BOOST_AUTO_TEST_CASE( a_skipped_partition_waits_ever_longer_until_it_is_clustered )
{
  recluster_schedule schedule( with_cap( 8 ) );
  const auto all = candidates( { "hafd.account_operations_p1", "hafd.account_operations_p2" } );

  BOOST_CHECK_EQUAL( schedule.skipped( "hafd.account_operations_p1", now ), 1u );
  BOOST_CHECK( ( names( schedule.to_start( all, {}, live, now ) ) == std::vector< std::string >{ "hafd.account_operations_p2" } ) );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, live, now + fc::seconds( 10 ) ).size(), 2u );

  // the second skip in a row doubles the delay
  BOOST_CHECK_EQUAL( schedule.skipped( "hafd.account_operations_p1", now ), 2u );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, live, now + fc::seconds( 19 ) ).size(), 1u );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, live, now + fc::seconds( 20 ) ).size(), 2u );

  // capped at MAX_RETRY_DELAY
  for ( int i = 0; i < 20; ++i )
    schedule.skipped( "hafd.account_operations_p1", now );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, live, now + fc::seconds( recluster_schedule::MAX_RETRY_DELAY.count() ) ).size(), 2u );

  schedule.clustered( "hafd.account_operations_p1" );
  BOOST_CHECK_EQUAL( schedule.to_start( all, {}, live, now ).size(), 2u );
  BOOST_CHECK_EQUAL( schedule.skipped( "hafd.account_operations_p1", now ), 1u );
}

BOOST_AUTO_TEST_SUITE_END()
