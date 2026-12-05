#pragma once

#include <cstdint>
#include <optional>
#include <utility>
#include <vector>

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * The operations hived has handed to its writers in this run, per batch: the rows of hafd.operations each range of
 * blocks gets. A count inside a batch is interpolated linearly. Blocks dumped before this run, by an earlier hived
 * process, are not counted.
 */
class dumped_operation_counts
{
public:
  /// Records that the blocks first_block .. last_block hold operations operations. A batch that does not follow the
  /// last one recorded starts the record anew.
  void on_batch( int64_t first_block, int64_t last_block, int64_t operations );

  /// The operations in the blocks after after_block up to to_block, or nullopt when the record does not cover them.
  /// A to_block past the last recorded batch counts up to it.
  std::optional< int64_t > operations_between( int64_t after_block, int64_t to_block ) const;

  /// How many blocks up to to_block hold operations operations, or nullopt when the record holds fewer.
  std::optional< int64_t > blocks_holding( int64_t to_block, int64_t operations ) const;

private:
  std::optional< int64_t > operations_up_to( int64_t block ) const;

  // ( block, operations in the record up to and including it ), at the ends of the recorded batches, from the block
  // before the first recorded one
  std::vector< std::pair< int64_t, int64_t > > _points;
};

/**
 * The lead a massive sync may take over a context: blocks, and the operations in them. A lead exceeds it only
 * when it exceeds both, so in a sparse range of the chain the context may trail by more blocks, as many as hold the
 * operations.
 */
struct max_lead
{
  int64_t blocks = 0;
  // 0: blocks only
  int64_t operations = 0;

  /// Whether a lead of lead_blocks blocks, which hold lead_operations operations (nullopt: not counted, so the blocks
  /// alone decide), exceeds percent percent of this maximum.
  bool exceeded_by( int64_t lead_blocks, std::optional< int64_t > lead_operations, int64_t percent ) const;

  /// This maximum, its blocks and operations factor times as many.
  max_lead scaled( int64_t factor ) const { return { blocks * factor, operations * factor }; }
};

} } } // namespace hive::plugins::sql_serializer
