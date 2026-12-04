#include <boost/test/unit_test.hpp>

#include <hive/plugins/sql_serializer/massive_sync_release.hpp>

#include <cstdint>

using hive::plugins::sql_serializer::massive_sync_release;

BOOST_AUTO_TEST_SUITE( massive_sync_release_tests )

BOOST_AUTO_TEST_CASE( pacing_ends_once_the_head_is_within_the_distance_of_the_target )
{
  const massive_sync_release release( 2'000'000, []{ return 112'100'014u; } );
  BOOST_CHECK( !release.reached_target( 0 ).has_value() );
  BOOST_CHECK( !release.reached_target( 110'100'013 ).has_value() );
  BOOST_CHECK_EQUAL( release.reached_target( 110'100'014 ).value(), 112'100'014u );
  BOOST_CHECK_EQUAL( release.reached_target( 112'100'014 ).value(), 112'100'014u );
  // a head past the target, e.g. a P2P sync that outran its estimate of the network head
  BOOST_CHECK_EQUAL( release.reached_target( 112'200'000 ).value(), 112'100'014u );
}

BOOST_AUTO_TEST_CASE( a_distance_beyond_the_target_ends_pacing_from_the_start )
{
  const massive_sync_release release( 2'000'000, []{ return 5'000'000u; } );
  BOOST_CHECK( !release.reached_target( 2'999'999 ).has_value() );
  BOOST_CHECK_EQUAL( release.reached_target( 3'000'000 ).value(), 5'000'000u );

  const massive_sync_release short_sync( 2'000'000, []{ return 1'000'000u; } );
  BOOST_CHECK_EQUAL( short_sync.reached_target( 0 ).value(), 1'000'000u );
}

BOOST_AUTO_TEST_CASE( distance_zero_or_an_unknown_target_never_ends_pacing )
{
  const massive_sync_release disabled( 0, []{ return 1'000u; } );
  BOOST_CHECK( !disabled.reached_target( 1'000 ).has_value() );
  BOOST_CHECK( !disabled.reached_target( 5'000 ).has_value() );

  const massive_sync_release unknown( 2'000'000, []{ return 0u; } );
  BOOST_CHECK( !unknown.reached_target( 100'000'000 ).has_value() );

  const massive_sync_release no_reader( 2'000'000, nullptr );
  BOOST_CHECK( !no_reader.reached_target( 100'000'000 ).has_value() );
}

BOOST_AUTO_TEST_CASE( the_target_is_read_at_each_check )
{
  uint32_t network_head = 3'000'000;
  const massive_sync_release release( 1'000'000, [&network_head]{ return network_head; } );
  BOOST_CHECK_EQUAL( release.reached_target( 2'000'000 ).value(), 3'000'000u );

  network_head = 3'500'000;
  BOOST_CHECK( !release.reached_target( 2'000'000 ).has_value() );
  BOOST_CHECK_EQUAL( release.reached_target( 2'500'000 ).value(), 3'500'000u );
}

BOOST_AUTO_TEST_SUITE_END()
