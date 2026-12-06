#include <boost/test/unit_test.hpp>

#include <hive/plugins/sql_serializer/massive_sync_pacing_rule.hpp>

#include <optional>
#include <stdexcept>

using hive::plugins::sql_serializer::max_lead;
using hive::plugins::sql_serializer::pacing_mode;
using hive::plugins::sql_serializer::pacing_rule;
using hive::plugins::sql_serializer::parse_pacing_mode;

namespace {
  const max_lead lead_1000{ 1000, 0 };

  pacing_rule rule( pacing_mode mode )
  {
    return pacing_rule( pacing_rule::settings{ mode, std::chrono::seconds( 600 ), 10 } );
  }

  pacing_rule::position at( const char* name, int64_t block, int64_t head )
  {
    return { name, block, head, head };
  }

  // whether a context with this bound starts holding a pause (above 100%) or keeps holding it (above 75%)
  bool holds( const pacing_rule::bound& bound, int64_t block, int64_t percent )
  {
    return bound.max_lead.exceeded_by( bound.reference - block, std::nullopt, percent );
  }

  const fc::time_point start = fc::time_point( fc::seconds( 1'000'000 ) );
}

BOOST_AUTO_TEST_SUITE( massive_sync_pacing_rule_tests )

BOOST_AUTO_TEST_CASE( modes_are_parsed_by_name )
{
  BOOST_CHECK( parse_pacing_mode( "head" ) == pacing_mode::head );
  BOOST_CHECK( parse_pacing_mode( "spread" ) == pacing_mode::spread );
  BOOST_CHECK( parse_pacing_mode( "slack" ) == pacing_mode::slack );
  BOOST_CHECK_EQUAL( to_string( pacing_mode::spread ), "spread" );
  BOOST_CHECK_THROW( parse_pacing_mode( "fastest" ), std::invalid_argument );
}

BOOST_AUTO_TEST_CASE( spread_is_the_default_mode )
{
  BOOST_CHECK( pacing_rule::settings{}.mode == pacing_mode::spread );
  BOOST_CHECK( pacing_rule( pacing_rule::settings{} ).mode() == pacing_mode::spread );
}

BOOST_AUTO_TEST_CASE( head_mode_bounds_every_context_by_the_last_block_it_may_be_given )
{
  auto head = rule( pacing_mode::head );
  const auto fastest = at( "fast", 9500, 10'000 );
  pacing_rule::position held{ "slow", 8000, 10'000, 9000 };

  const auto bound = head.bound_for( held, lead_1000, &fastest, start );
  BOOST_CHECK_EQUAL( bound.reference, 9000 );
  BOOST_CHECK( bound.reference_context.empty() );
  BOOST_CHECK( !bound.slack );
  BOOST_CHECK( !holds( bound, 8000, 100 ) );
  BOOST_CHECK( holds( bound, 7999, 100 ) );
  // resumes once within 75%
  BOOST_CHECK( holds( bound, 8249, 75 ) );
  BOOST_CHECK( !holds( bound, 8250, 75 ) );
}

BOOST_AUTO_TEST_CASE( spread_mode_bounds_a_context_by_the_fastest_paced_one )
{
  auto spread = rule( pacing_mode::spread );
  const auto fastest = at( "fast", 6000, 10'000 );

  // 4000 behind the head, but within its maximum lead of the fastest: no pause
  const auto behind_head = spread.bound_for( at( "slow", 6000 - 1000, 10'000 ), lead_1000, &fastest, start );
  BOOST_CHECK_EQUAL( behind_head.reference, 6000 );
  BOOST_CHECK_EQUAL( behind_head.reference_context, "fast" );
  BOOST_CHECK( !holds( behind_head, 5000, 100 ) );

  // further behind the fastest: pauses, and resumes within 75% of the fastest
  const auto too_far = spread.bound_for( at( "slow", 4999, 10'000 ), lead_1000, &fastest, start );
  BOOST_CHECK( holds( too_far, 4999, 100 ) );
  BOOST_CHECK( holds( too_far, 5249, 75 ) );
  BOOST_CHECK( !holds( too_far, 5250, 75 ) );

  // the fastest itself is bounded by the head
  const auto leader = spread.bound_for( fastest, lead_1000, &fastest, start );
  BOOST_CHECK_EQUAL( leader.reference, 10'000 );
  BOOST_CHECK( leader.reference_context.empty() );
  BOOST_CHECK( holds( leader, 6000, 100 ) );

  // nor beyond the last block the context may be given
  const auto far_ahead = at( "far", 9900, 10'000 );
  const auto held_back = spread.bound_for( pacing_rule::position{ "slow", 8000, 10'000, 8500 }, lead_1000, &far_ahead, start );
  BOOST_CHECK_EQUAL( held_back.reference, 8500 );
  BOOST_CHECK( held_back.reference_context.empty() );

  // no paced context up to the head: the head
  BOOST_CHECK_EQUAL( spread.bound_for( at( "slow", 5000, 10'000 ), lead_1000, nullptr, start ).reference, 10'000 );
}

BOOST_AUTO_TEST_CASE( slack_mode_allows_a_context_keeping_up_with_the_head_its_slack_cap )
{
  auto slack = rule( pacing_mode::slack );
  const auto minutes = []( int64_t m ) { return start + fc::seconds( m * 60 ); };

  // read for less than the window: not keeping up yet, so its maximum lead bounds it
  auto first = slack.bound_for( at( "app", 10'000, 12'000 ), lead_1000, nullptr, start );
  BOOST_CHECK( !first.slack );
  BOOST_CHECK( holds( first, 10'000, 100 ) );
  BOOST_CHECK( !slack.bound_for( at( "app", 13'000, 15'000 ), lead_1000, nullptr, minutes( 5 ) ).slack );

  // its lag no larger than 10 minutes before: the slack cap of 10 times the maximum lead
  const auto keeping_up = slack.bound_for( at( "app", 16'500, 18'000 ), lead_1000, nullptr, minutes( 10 ) );
  BOOST_CHECK( keeping_up.slack );
  BOOST_CHECK_EQUAL( keeping_up.max_lead.blocks, 10'000 );
  BOOST_CHECK( !holds( keeping_up, 16'500, 100 ) );
  // beyond the slack cap it pauses even while keeping up
  BOOST_CHECK( holds( keeping_up, 7999, 100 ) );

  // its lag grew over the last 10 minutes (from 2000 at 5 minutes): its maximum lead again
  const auto falling_behind = slack.bound_for( at( "app", 17'000, 21'000 ), lead_1000, nullptr, minutes( 15 ) );
  BOOST_CHECK( !falling_behind.slack );
  BOOST_CHECK_EQUAL( falling_behind.max_lead.blocks, 1000 );
  BOOST_CHECK( holds( falling_behind, 17'000, 100 ) );

  // during the pause the head stands still and the context closes in: keeping up, it resumes within 75% of the cap
  const auto catching_up = slack.bound_for( at( "app", 18'000, 21'000 ), lead_1000, nullptr, minutes( 25 ) );
  BOOST_CHECK( catching_up.slack );
  BOOST_CHECK( !holds( catching_up, 18'000, 75 ) );
}

BOOST_AUTO_TEST_CASE( slack_mode_forgets_the_lags_of_contexts_no_longer_paced )
{
  auto slack = rule( pacing_mode::slack );
  slack.bound_for( at( "app", 10'000, 12'000 ), lead_1000, nullptr, start );
  slack.keep_only( {} );
  // its record starts anew, so it has not kept up for the window yet
  BOOST_CHECK( !slack.bound_for( at( "app", 11'000, 12'000 ), lead_1000, nullptr, start + fc::seconds( 600 ) ).slack );
}

BOOST_AUTO_TEST_CASE( the_density_allowance_scales_with_the_slack_cap )
{
  const max_lead cap = max_lead{ 1000, 20'000 }.scaled( 10 );
  BOOST_CHECK_EQUAL( cap.blocks, 10'000 );
  BOOST_CHECK_EQUAL( cap.operations, 200'000 );
}

BOOST_AUTO_TEST_SUITE_END()
