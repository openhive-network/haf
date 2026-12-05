#pragma once

#include <cstdint>
#include <functional>
#include <optional>

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * Where massive sync pacing ends: once HAF's head is within distance blocks of the block the massive sync ends at,
 * so that HAF reaches it, and starts its index phase, while the applications finish their last stretch.
 * The target is read anew at each check, since a P2P sync's estimate of the network head moves.
 */
class massive_sync_release
{
public:
  /// The block the massive sync ends at; 0 when it is not known.
  using target_reader = std::function< uint32_t() >;

  /// The block a massive sync that starts with a replay ends at. replay_end is the last block the replay applies;
  /// when hived goes on to a P2P sync after it (replay_ends_sync false), the massive sync ends at network_head, the
  /// estimate of the network's head, if that is higher, so a block log behind the network does not end pacing early.
  static uint32_t replay_sync_end( uint32_t replay_end, bool replay_ends_sync, uint32_t network_head );

  /// distance 0 never ends pacing.
  massive_sync_release( uint32_t distance, target_reader target );

  /// The target block when HAF's head head is within the distance of it, nullopt otherwise.
  std::optional< uint32_t > reached_target( uint32_t head ) const;

  uint32_t distance() const { return _distance; }

private:
  const uint32_t _distance;
  const target_reader _target;
};

} } } // namespace hive::plugins::sql_serializer
