#include <boost/test/unit_test.hpp>

#include <hive/plugins/sql_serializer/massive_sync_lead.hpp>

#include <optional>

using hive::plugins::sql_serializer::dumped_operation_counts;
using hive::plugins::sql_serializer::max_lead;

namespace {
  // blocks 1 .. 3000 hold 2 operations each, blocks 3001 .. 4000 hold 50 each
  dumped_operation_counts sparse_then_dense()
  {
    dumped_operation_counts counts;
    counts.on_batch( 1, 1000, 2000 );
    counts.on_batch( 1001, 2000, 2000 );
    counts.on_batch( 2001, 3000, 2000 );
    counts.on_batch( 3001, 4000, 50000 );
    return counts;
  }
}

BOOST_AUTO_TEST_SUITE( massive_sync_lead_tests )

BOOST_AUTO_TEST_CASE( operations_are_counted_and_interpolated_within_a_batch )
{
  const auto counts = sparse_then_dense();
  BOOST_CHECK_EQUAL( counts.operations_between( 0, 4000 ).value(), 56000 );
  BOOST_CHECK_EQUAL( counts.operations_between( 1000, 3000 ).value(), 4000 );
  BOOST_CHECK_EQUAL( counts.operations_between( 2500, 3500 ).value(), 1000 + 25000 );
  BOOST_CHECK_EQUAL( counts.operations_between( 3500, 3500 ).value(), 0 );
  // past the last recorded batch nothing more is counted
  BOOST_CHECK_EQUAL( counts.operations_between( 3000, 5000 ).value(), 50000 );
}

BOOST_AUTO_TEST_CASE( blocks_before_the_record_are_not_counted )
{
  dumped_operation_counts counts;
  BOOST_CHECK( !counts.operations_between( 0, 10 ).has_value() );

  counts.on_batch( 5001, 6000, 1000 );
  BOOST_CHECK( !counts.operations_between( 4000, 6000 ).has_value() );
  BOOST_CHECK_EQUAL( counts.operations_between( 5000, 6000 ).value(), 1000 );
}

BOOST_AUTO_TEST_CASE( a_batch_not_following_the_last_restarts_the_record )
{
  auto counts = sparse_then_dense();
  counts.on_batch( 10001, 11000, 7000 );
  BOOST_CHECK( !counts.operations_between( 3000, 11000 ).has_value() );
  BOOST_CHECK_EQUAL( counts.operations_between( 10000, 11000 ).value(), 7000 );
}

BOOST_AUTO_TEST_CASE( blocks_holding_converts_operations_back_to_blocks )
{
  const auto counts = sparse_then_dense();
  // in the dense range 50 operations a block
  BOOST_CHECK_EQUAL( counts.blocks_holding( 4000, 25000 ).value(), 500 );
  // all 50000 of the dense range and 1000 more at 2 a block
  BOOST_CHECK_EQUAL( counts.blocks_holding( 4000, 51000 ).value(), 1500 );
  BOOST_CHECK_EQUAL( counts.blocks_holding( 4000, 56000 ).value(), 4000 );
  BOOST_CHECK_EQUAL( counts.blocks_holding( 4000, 0 ).value(), 0 );
  BOOST_CHECK( !counts.blocks_holding( 4000, 56001 ).has_value() );
  BOOST_CHECK( !dumped_operation_counts{}.blocks_holding( 4000, 1 ).has_value() );
}

BOOST_AUTO_TEST_CASE( a_lead_exceeds_only_when_it_exceeds_blocks_and_operations )
{
  // a maximum lead of 1000 blocks at 20 operations a block
  const max_lead lead{ 1000, 20000 };
  const auto counts = sparse_then_dense();

  // a context 2000 blocks behind in the sparse range trails by 4000 operations: not too far behind
  BOOST_CHECK( !lead.exceeded_by( 2000, counts.operations_between( 1000, 3000 ), 100 ) );
  // 1001 blocks behind in the dense range: about 50000 operations, too far behind
  BOOST_CHECK( lead.exceeded_by( 1001, counts.operations_between( 2999, 4000 ), 100 ) );
  // within the blocks, however many operations
  BOOST_CHECK( !lead.exceeded_by( 1000, 1'000'000, 100 ) );
  // operations not counted: the blocks alone decide
  BOOST_CHECK( lead.exceeded_by( 1001, std::nullopt, 100 ) );
  // blocks only
  BOOST_CHECK( ( max_lead{ 1000, 0 } ).exceeded_by( 1001, 0, 100 ) );
}

BOOST_AUTO_TEST_CASE( the_low_watermark_is_reached_within_either_bound )
{
  const max_lead lead{ 1000, 20000 };
  // above both 75% marks: still holding
  BOOST_CHECK( lead.exceeded_by( 900, 18000, 75 ) );
  // within 75% of the operations
  BOOST_CHECK( !lead.exceeded_by( 900, 15000, 75 ) );
  // within 75% of the blocks
  BOOST_CHECK( !lead.exceeded_by( 750, 18000, 75 ) );
}

BOOST_AUTO_TEST_SUITE_END()
