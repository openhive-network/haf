#include <hive/plugins/sql_serializer/massive_sync_release.hpp>

#include <utility>

namespace hive { namespace plugins { namespace sql_serializer {

massive_sync_release::massive_sync_release( uint32_t distance, target_reader target )
  : _distance( distance )
  , _target( std::move( target ) )
{
}

std::optional< uint32_t > massive_sync_release::reached_target( uint32_t head ) const
{
  if ( _distance == 0 || !_target )
    return std::nullopt;
  const uint32_t target = _target();
  if ( target == 0 || static_cast< int64_t >( head ) + _distance < target )
    return std::nullopt;
  return target;
}

} } } // namespace hive::plugins::sql_serializer
