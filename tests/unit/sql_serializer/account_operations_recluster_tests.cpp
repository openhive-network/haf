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

BOOST_AUTO_TEST_CASE( is_off_by_default_and_then_caps_the_partitions_it_clusters_at_2_gb )
{
  const account_operations_recluster_settings defaults;
  BOOST_CHECK( !defaults.is_enabled() );
  BOOST_CHECK( recluster_schedule( defaults ).to_start( candidates( { "hafd.account_operations_p1" } ), {}, live, now ).empty() );

  // HAF's irreversible head is 3 s old while live; past the default 10 s no CLUSTER starts
  account_operations_recluster_settings enabled = defaults;
  enabled.max_concurrent = 1;
  const recluster_schedule schedule( enabled );
  BOOST_CHECK( !schedule.is_lagging( std::chrono::seconds( 10 ) ) );
  BOOST_CHECK( schedule.is_lagging( std::chrono::seconds( 11 ) ) );

  const int64_t gb2 = int64_t( 2048 ) << 20;
  BOOST_CHECK( !schedule.is_too_large( { "hafd.account_operations_p1", 1, 1, gb2 } ) );
  BOOST_CHECK( schedule.is_too_large( { "hafd.account_operations_p1", 1, 1, gb2 + 1 } ) );
}

BOOST_AUTO_TEST_CASE( passes_over_partitions_larger_than_the_cap_unless_it_is_lifted )
{
  account_operations_recluster_settings settings = with_cap( 2 );
  settings.max_partition_bytes = 1'000;
  // the longest tail is the largest partition, which is left to the split or an operator
  const std::vector< recluster_schedule::candidate > all{
    { "hafd.account_operations_p1", 3'000'000, 10'000'000, 1'001 },
    { "hafd.account_operations_p2", 2'000'000, 10'000'000, 1'000 },
    { "hafd.account_operations_p3", 1'000'000, 10'000'000, 10 } };

  const recluster_schedule capped( settings );
  BOOST_CHECK( ( names( capped.to_start( all, {}, live, now ) ) == std::vector< std::string >{ "hafd.account_operations_p2", "hafd.account_operations_p3" } ) );

  settings.max_partition_bytes = 0;
  const recluster_schedule uncapped( settings );
  BOOST_CHECK( !uncapped.is_too_large( all[ 0 ] ) );
  BOOST_CHECK( ( names( uncapped.to_start( all, {}, live, now ) ) == std::vector< std::string >{ "hafd.account_operations_p1", "hafd.account_operations_p2" } ) );
}

BOOST_AUTO_TEST_SUITE_END()
