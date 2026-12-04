#include <hive/plugins/sql_serializer/massive_sync_lead.hpp>

#include <algorithm>
#include <iterator>

namespace hive { namespace plugins { namespace sql_serializer {

void dumped_operation_counts::on_batch( int64_t first_block, int64_t last_block, int64_t operations )
{
  if ( last_block < first_block )
    return;
  if ( _points.empty() || _points.back().first != first_block - 1 )
  {
    _points.clear();
    _points.emplace_back( first_block - 1, 0 );
  }
  _points.emplace_back( last_block, _points.back().second + operations );
}

std::optional< int64_t > dumped_operation_counts::operations_up_to( int64_t block ) const
{
  if ( _points.empty() || block < _points.front().first )
    return std::nullopt;
  if ( block >= _points.back().first )
    return _points.back().second;

  const auto next = std::upper_bound( _points.begin(), _points.end(), block,
    []( int64_t b, const std::pair< int64_t, int64_t >& point ) { return b < point.first; } );
  const auto prev = std::prev( next );
  return prev->second + ( next->second - prev->second ) * ( block - prev->first ) / ( next->first - prev->first );
}

std::optional< int64_t > dumped_operation_counts::operations_between( int64_t after_block, int64_t to_block ) const
{
  if ( to_block <= after_block )
    return 0;
  const auto from = operations_up_to( after_block );
  const auto to = operations_up_to( to_block );
  if ( !from || !to )
    return std::nullopt;
  return *to - *from;
}

std::optional< int64_t > dumped_operation_counts::blocks_holding( int64_t to_block, int64_t operations ) const
{
  const auto to = operations_up_to( to_block );
  if ( !to )
    return std::nullopt;
  if ( operations <= 0 )
    return 0;
  const int64_t target = *to - operations;
  if ( target < _points.front().second )
    return std::nullopt;

  const auto at = std::lower_bound( _points.begin(), _points.end(), target,
    []( const std::pair< int64_t, int64_t >& point, int64_t ops ) { return point.second < ops; } );
  int64_t block = at->first;
  if ( at != _points.begin() )
  {
    const auto prev = std::prev( at );
    block = prev->first + ( target - prev->second ) * ( at->first - prev->first ) / ( at->second - prev->second );
  }
  return to_block - block;
}

bool max_lead::exceeded_by( int64_t lead_blocks, std::optional< int64_t > lead_operations, int64_t percent ) const
{
  if ( lead_blocks <= blocks * percent / 100 )
    return false;
  return operations <= 0 || !lead_operations || *lead_operations > operations * percent / 100;
}

} } } // namespace hive::plugins::sql_serializer
