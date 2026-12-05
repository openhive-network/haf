#include <hive/plugins/sql_serializer/massive_sync_pacing_rule.hpp>

#include <initializer_list>
#include <iterator>
#include <stdexcept>

namespace hive { namespace plugins { namespace sql_serializer {

pacing_mode parse_pacing_mode( const std::string& name )
{
  for ( const auto mode : { pacing_mode::head, pacing_mode::spread, pacing_mode::slack } )
    if ( name == to_string( mode ) )
      return mode;
  throw std::invalid_argument( "Unknown massive sync pacing mode: " + name + ", expected head, spread or slack" );
}

const char* to_string( pacing_mode mode )
{
  switch ( mode )
  {
    case pacing_mode::head:
      return "head";
    case pacing_mode::spread:
      return "spread";
    case pacing_mode::slack:
      return "slack";
  }
  return "unknown";
}

pacing_rule::pacing_rule( settings rule_settings )
  : _settings( rule_settings )
{
}

pacing_rule::bound pacing_rule::bound_for( const position& context, const max_lead& registered, const position* fastest, fc::time_point now )
{
  bound result;
  result.reference = context.available;
  result.max_lead = registered;

  switch ( _settings.mode )
  {
    case pacing_mode::head:
      break;
    case pacing_mode::spread:
      if ( fastest && fastest->current_block_num > context.current_block_num && fastest->current_block_num < context.available )
      {
        result.reference = fastest->current_block_num;
        result.reference_context = fastest->name;
      }
      break;
    case pacing_mode::slack:
      if ( keeps_up( context.name, now, context.head - context.current_block_num ) )
      {
        result.max_lead = registered.scaled( _settings.slack_factor );
        result.slack = true;
      }
      break;
  }
  return result;
}

bool pacing_rule::keeps_up( const std::string& name, fc::time_point now, int64_t lag )
{
  auto& lags = _lags[ name ];
  lags.emplace_back( now, lag );
  const fc::time_point window_start = now - fc::seconds( _settings.slack_window.count() );
  while ( lags.size() > 1 && lags[ 1 ].first <= window_start )
    lags.pop_front();
  return lags.front().first <= window_start && lag <= lags.front().second;
}

void pacing_rule::keep_only( const std::set< std::string >& paced )
{
  for ( auto it = _lags.begin(); it != _lags.end(); )
    it = paced.count( it->first ) ? std::next( it ) : _lags.erase( it );
}

} } } // namespace hive::plugins::sql_serializer
