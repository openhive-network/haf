#include <hive/plugins/sql_serializer/massive_sync_pacing.hpp>

#include <appbase/application.hpp>

#include <fc/log/logger.hpp>

#include <algorithm>
#include <iterator>
#include <sstream>
#include <thread>

namespace hive { namespace plugins { namespace sql_serializer {

namespace {

constexpr int64_t MB = 1024 * 1024;

} // namespace

massive_sync_pacing::massive_sync_pacing( std::string db_url, appbase::application& app, settings pacing_settings, massive_sync_release::target_reader sync_target )
  : _db_url( std::move( db_url ) )
  , _app( app )
  , _settings( pacing_settings )
  , _rule( pacing_settings.rule )
  , _release( pacing_settings.release_distance, std::move( sync_target ) )
{
  ilog( "Massive sync pacing is on: block dumping pauses while a context registered with hive.app_set_massive_sync_pacing is too far behind, unless it processes no blocks (finalizing or restoring its indexes) or did not move for ${st} s (0: never ignored); ${m}; a maximum lead of N blocks also allows N * ${d} operations; a context that consumes the chunks of psql-operation-stage (${so}) is also held within psql-operation-stage-cap-mb less ${sm} blocks' worth of them; a context holding a pause for ${s} s is ignored; pacing ends ${r} blocks before the end of the massive sync (0: never); the contexts not live are logged every ${i} s",
    ( "m", describe_mode() )( "st", _settings.stall_time.count() )( "d", _settings.dense_operations_per_block )
    ( "sm", operation_stage::RETAIN_MARGIN_BLOCKS )( "so", _settings.stage.enabled )( "s", _settings.max_pause.count() )( "r", _settings.release_distance )( "i", SPREAD_LOG_INTERVAL.count() ) );
}

std::string massive_sync_pacing::describe_mode() const
{
  std::ostringstream text;
  text << "pacing mode " << to_string( _rule.mode() );
  switch ( _rule.mode() )
  {
    case pacing_mode::head:
      break;
    case pacing_mode::spread:
      text << " (leads behind the fastest paced context)";
      break;
    case pacing_mode::slack:
      text << " (" << _rule.rule_settings().slack_factor << " times the max lead while a context's lag is no larger than "
        << _rule.rule_settings().slack_window.count() << " s before)";
      break;
  }
  return text.str();
}

void massive_sync_pacing::on_batch_dispatched( int64_t first_block, int64_t last_block, int64_t operations )
{
  _dumped_operations.on_batch( first_block, last_block, operations );
}

std::string massive_sync_pacing::context_lag::describe_lead() const
{
  std::ostringstream text;
  text << lead() << " blocks and ";
  if ( lead_operations )
    text << *lead_operations << " operations";
  else
    text << "uncounted operations";
  if ( stage_max_lead_bytes )
    text << ", " << stage_lead_bytes / MB << " MB of staged chunks";
  return text.str();
}

std::string massive_sync_pacing::context_lag::describe_max_lead() const
{
  std::ostringstream text;
  text << bound.max_lead.blocks << " blocks";
  if ( bound.max_lead.operations > 0 )
  {
    text << " or " << bound.max_lead.operations << " operations";
    if ( operations_lead_blocks )
      text << " (effective " << std::max( bound.max_lead.blocks, *operations_lead_blocks ) << " blocks)";
  }
  if ( bound.slack )
    text << ", slack cap";
  if ( stage_max_lead_bytes )
    text << ", at most " << *stage_max_lead_bytes / MB << " MB of staged chunks";
  return text.str();
}

std::string massive_sync_pacing::context_lag::describe_reference() const
{
  std::ostringstream text;
  text << "block " << bound.reference;
  if ( bound.reference_context.empty() )
    text << ", the last it may be given";
  else
    text << ", where the fastest paced context " << bound.reference_context << " is";
  return text.str();
}

std::string massive_sync_pacing::context_lag::describe_stage() const
{
  return stage.empty() ? "no stage yet" : "stage " + stage;
}

void massive_sync_pacing::on_batch_dumped( uint32_t block_num )
{
  _dumped_block_num.store( block_num );
}

void massive_sync_pacing::release_if_reached( uint32_t head )
{
  if ( _released )
    return;
  if ( const auto target = _release.reached_target( head ) )
  {
    _released = true;
    ilog( "Massive sync pacing ends: HAF's head ${h} is within ${d} blocks of block ${t}, where this massive sync ends, so HAF goes on to it while the contexts finish; they are still logged",
      ( "h", head )( "d", _release.distance() )( "t", *target ) );
  }
}

void massive_sync_pacing::wait_for_registered_contexts()
{
  const uint32_t dumped_block_num = _dumped_block_num.load();
  if ( dumped_block_num == _checked_block_num )
    return;
  _checked_block_num = dumped_block_num;

  release_if_reached( dumped_block_num );
  if ( _released && fc::time_point::now() - _spread_logged_at < fc::seconds( SPREAD_LOG_INTERVAL.count() ) )
    return;

  std::vector< context_lag > lags;
  for ( ;; )
  {
    if ( !read_lags( lags ) )
    {
      if ( _paused )
        log_pause_end( lags, "ended: the registered contexts could not be read" );
      _holding_since.clear();
      return;
    }

    const auto now = fc::time_point::now();
    const auto holding = _released ? std::vector< context_lag >{} : holding_contexts( lags, now );
    const bool pause_starts_or_ends = _paused == holding.empty();
    const bool spread_due = pause_starts_or_ends || now - _spread_logged_at >= fc::seconds( SPREAD_LOG_INTERVAL.count() );
    if ( holding.empty() )
    {
      // once released no context holds, so a pause that ends then ends by the release
      if ( _paused )
        log_pause_end( lags, _released ? "ended by the release" : "resumed" );
      if ( spread_due )
        log_spread( lags, now );
      return;
    }

    if ( !_paused )
    {
      _paused = true;
      _pause_start = now;
      _pause_cause = holding.front();
      ilog( "Massive sync pacing pauses block dumping: context ${c} at block ${b} is ${l} behind ${a} (HAF's head ${h}), more than its max lead ${m}; dumping resumes once it is within ${w}% of either; ${p}",
        ( "c", _pause_cause.name )( "b", _pause_cause.current_block_num )( "l", _pause_cause.describe_lead() )( "a", _pause_cause.describe_reference() )
        ( "h", _pause_cause.head )( "m", _pause_cause.describe_max_lead() )( "w", LOW_WATERMARK_PERCENT )( "p", describe_mode() ) );
    }
    if ( spread_due )
      log_spread( lags, now );

    std::this_thread::sleep_for( POLL_INTERVAL );
    if ( _app.is_interrupt_request() )
    {
      log_pause_end( lags, "ended by shutdown" );
      log_spread( lags, fc::time_point::now() );
      return;
    }
    release_if_reached( _dumped_block_num.load() );
  }
}

bool massive_sync_pacing::read_lags( std::vector< context_lag >& lags )
{
  lags.clear();
  try
  {
    if ( !_conn )
      _conn = std::make_unique< pqxx::connection >( _db_url );
    pqxx::nontransaction tx( *_conn );
    for ( const auto& row : tx.exec( "SELECT name, current_block_num, max_lead_blocks, head_block, available_block, stage, processing_blocks, last_active_at FROM hive.massive_sync_contexts()" ) )
    {
      context_lag lag;
      lag.name = row[ "name" ].as< std::string >();
      lag.current_block_num = row[ "current_block_num" ].as< int64_t >();
      lag.max_lead.blocks = row[ "max_lead_blocks" ].as< int64_t >( 0 );
      lag.max_lead.operations = lag.max_lead.blocks * _settings.dense_operations_per_block;
      lag.head = row[ "head_block" ].as< int64_t >();
      lag.available = row[ "available_block" ].as< int64_t >();
      lag.stage = row[ "stage" ].as< std::string >( "" );
      lag.processing_blocks = row[ "processing_blocks" ].as< bool >();
      lag.last_active_at = row[ "last_active_at" ].as< std::string >( "" );
      lags.push_back( std::move( lag ) );
    }

    if ( _settings.stage.enabled )
    {
      if ( _stage_cap_bytes == 0 )
        _stage_cap_bytes = operation_stage::cap_bytes( _settings.stage, tx );
      for ( const auto& row : tx.exec_params( "SELECT name, lead_bytes, max_lead_bytes FROM hive.operation_stage_leads( $1, $2, $3 )"
          , _stage_cap_bytes, operation_stage::LOOKAHEAD_BLOCKS, operation_stage::RETAIN_MARGIN_BLOCKS ) )
      {
        const auto lag = std::find_if( lags.begin(), lags.end(), [&row]( const context_lag& l ) { return l.name == row[ "name" ].as< std::string >(); } );
        if ( lag == lags.end() || row[ "max_lead_bytes" ].is_null() )
          continue;
        lag->stage_lead_bytes = row[ "lead_bytes" ].as< int64_t >();
        lag->stage_max_lead_bytes = row[ "max_lead_bytes" ].as< int64_t >();
      }
    }
  }
  catch ( const pqxx::failure& e )
  {
    _conn.reset();
    lags.clear();
    if ( !_reading_failed )
      wlog( "Massive sync pacing could not read the registered contexts: ${e}; block dumping goes on unpaced until they can be read", ( "e", e.what() ) );
    _reading_failed = true;
    return false;
  }

  // the fastest is taken among the paced contexts up to HAF's head: those past it wait for their start block
  std::optional< pacing_rule::position > fastest;
  std::set< std::string > paced;
  for ( const auto& lag : lags )
  {
    if ( !lag.paced() )
      continue;
    paced.insert( lag.name );
    if ( lag.current_block_num <= lag.head && ( !fastest || lag.current_block_num > fastest->current_block_num ) )
      fastest = lag.position();
  }
  _rule.keep_only( paced );

  const auto now = fc::time_point::now();
  for ( auto& lag : lags )
  {
    if ( lag.paced() )
      lag.bound = _rule.bound_for( lag.position(), lag.max_lead, fastest ? &*fastest : nullptr, now );
    else
      lag.bound = pacing_rule::bound{ lag.available, {}, lag.max_lead, false };
    lag.lead_operations = _dumped_operations.operations_between( lag.current_block_num, lag.bound.reference );
    if ( lag.bound.max_lead.operations > 0 )
      lag.operations_lead_blocks = _dumped_operations.blocks_holding( lag.bound.reference, lag.bound.max_lead.operations );
  }

  if ( _reading_failed )
    ilog( "Massive sync pacing reads the registered contexts again" );
  _reading_failed = false;
  return true;
}

std::vector< massive_sync_pacing::context_lag > massive_sync_pacing::holding_contexts( const std::vector< context_lag >& lags, fc::time_point now )
{
  std::vector< context_lag > holding;
  std::map< std::string, fc::time_point > holding_since;
  std::set< std::string > listed;

  for ( const auto& lag : lags )
  {
    if ( !lag.registered() )
      continue;
    listed.insert( lag.name );

    if ( stalled( lag, now ) )
      continue;

    if ( !lag.processing_blocks )
    {
      if ( _not_processing.insert( lag.name ).second )
        ilog( "Massive sync pacing does not pace context ${c}: at block ${b}, in its ${s}, it is finalizing or restoring its indexes and processes no blocks",
          ( "c", lag.name )( "b", lag.current_block_num )( "s", lag.describe_stage() ) );
      continue;
    }
    if ( _not_processing.erase( lag.name ) )
      ilog( "Massive sync pacing paces context ${c} again: at block ${b}, in its ${s}, it processes blocks",
        ( "c", lag.name )( "b", lag.current_block_num )( "s", lag.describe_stage() ) );

    if ( _ignored.count( lag.name ) )
    {
      if ( !lag.exceeds( LOW_WATERMARK_PERCENT ) )
      {
        _ignored.erase( lag.name );
        ilog( "Massive sync pacing paces context ${c} again: at block ${b} it is ${l} behind ${a} (HAF's head ${h}), within ${w}% of its max lead ${m}",
          ( "c", lag.name )( "b", lag.current_block_num )( "l", lag.describe_lead() )( "a", lag.describe_reference() )( "h", lag.head )
          ( "w", LOW_WATERMARK_PERCENT )( "m", lag.describe_max_lead() ) );
      }
      continue;
    }

    // hysteresis: a context starts holding above its max lead and stops at its low watermark
    const auto was_holding = _holding_since.find( lag.name );
    const bool holds = lag.exceeds( was_holding != _holding_since.end() ? LOW_WATERMARK_PERCENT : 100 );
    if ( !holds )
      continue;

    const fc::time_point since = was_holding != _holding_since.end() ? was_holding->second : now;
    if ( now - since >= fc::seconds( _settings.max_pause.count() ) )
    {
      wlog( "Massive sync pacing ignores context ${c}: it has held block dumping for ${t} s at block ${b}, in its ${s}, ${l} behind ${a} (HAF's head ${h}, max lead ${m}); it is paced again once within ${w}% of either",
        ( "c", lag.name )( "t", ( now - since ).to_seconds() )( "b", lag.current_block_num )( "s", lag.describe_stage() )( "l", lag.describe_lead() )( "a", lag.describe_reference() )
        ( "h", lag.head )( "m", lag.describe_max_lead() )( "w", LOW_WATERMARK_PERCENT ) );
      _ignored.insert( lag.name );
      continue;
    }

    holding_since.emplace( lag.name, since );
    holding.push_back( lag );
  }

  // a context no longer registered or syncing is forgotten
  for ( auto it = _ignored.begin(); it != _ignored.end(); )
    it = listed.count( *it ) ? std::next( it ) : _ignored.erase( it );
  for ( auto it = _not_processing.begin(); it != _not_processing.end(); )
    it = listed.count( *it ) ? std::next( it ) : _not_processing.erase( it );
  for ( auto it = _stalled.begin(); it != _stalled.end(); )
    it = listed.count( *it ) ? std::next( it ) : _stalled.erase( it );
  for ( auto it = _activity.begin(); it != _activity.end(); )
    it = listed.count( it->first ) ? std::next( it ) : _activity.erase( it );

  _holding_since = std::move( holding_since );
  return holding;
}

bool massive_sync_pacing::stalled( const context_lag& lag, fc::time_point now )
{
  auto [ seen, first_read ] = _activity.try_emplace( lag.name, activity{ lag.current_block_num, lag.last_active_at, now } );
  if ( !first_read && ( seen->second.current_block_num != lag.current_block_num || seen->second.last_active_at != lag.last_active_at ) )
    seen->second = activity{ lag.current_block_num, lag.last_active_at, now };

  const auto still = now - seen->second.since;
  const bool is_stalled = _settings.stall_time.count() > 0 && still >= fc::seconds( _settings.stall_time.count() );
  if ( is_stalled && _stalled.insert( lag.name ).second )
    wlog( "Massive sync pacing does not pace context ${c}: it has not moved for ${t} s, at block ${b}, in its ${s}, last active at ${a}, so its application is not running; it is paced again once it moves",
      ( "c", lag.name )( "t", still.to_seconds() )( "b", lag.current_block_num )( "s", lag.describe_stage() )( "a", lag.last_active_at ) );
  else if ( !is_stalled && _stalled.erase( lag.name ) )
    ilog( "Massive sync pacing paces context ${c} again: it moved, to block ${b}, in its ${s}, last active at ${a}",
      ( "c", lag.name )( "b", lag.current_block_num )( "s", lag.describe_stage() )( "a", lag.last_active_at ) );
  return is_stalled;
}

void massive_sync_pacing::log_pause_end( const std::vector< context_lag >& lags, const char* how )
{
  context_lag cause = _pause_cause;
  for ( const auto& lag : lags )
    if ( lag.name == cause.name )
      cause = lag;

  ilog( "PROFILE: Massive sync pacing paused block dumping for ${t} s, ${how}: context ${c} was at block ${b0}, ${l0} behind ${a0} (HAF's head ${h0}, max lead ${m}), and is at block ${b}, ${l} behind, HAF's head ${h}",
    ( "t", ( fc::time_point::now() - _pause_start ).count() / 1'000'000.0 )( "how", how )
    ( "c", _pause_cause.name )( "b0", _pause_cause.current_block_num )( "l0", _pause_cause.describe_lead() )( "a0", _pause_cause.describe_reference() )
    ( "h0", _pause_cause.head )( "m", _pause_cause.describe_max_lead() )( "b", cause.current_block_num )( "l", cause.describe_lead() )( "h", cause.head ) );
  _paused = false;
}

void massive_sync_pacing::log_spread( const std::vector< context_lag >& lags, fc::time_point now )
{
  if ( lags.empty() )
    return;

  // the contexts are read the furthest behind first, so those at block 0 lead and those past HAF's head, which
  // wait for their start block, trail; the spread is taken between the two
  const int64_t head = lags.front().head;
  const auto syncing_begin = std::partition_point( lags.begin(), lags.end(), []( const context_lag& lag ) { return lag.current_block_num <= 0; } );
  const auto waiting_begin = std::partition_point( syncing_begin, lags.end(), [head]( const context_lag& lag ) { return lag.current_block_num <= head; } );

  std::ostringstream spread;
  if ( syncing_begin == waiting_begin )
    spread << "no context between block 1 and HAF's head " << head;
  else
  {
    const context_lag& slowest = *syncing_begin;
    const context_lag& fastest = *std::prev( waiting_begin );
    spread << fastest.current_block_num - slowest.current_block_num << " blocks between " << slowest.name << " at block " << slowest.current_block_num
      << " and " << fastest.name << " at block " << fastest.current_block_num << ", HAF's head " << head
      << ", among the " << std::distance( syncing_begin, waiting_begin ) << " contexts from block 1 to the head";
  }
  spread << " (" << std::distance( lags.begin(), syncing_begin ) << " at block 0 not counted)";

  std::ostringstream contexts;
  for ( auto lag = lags.begin(); lag != waiting_begin; ++lag )
  {
    if ( lag != lags.begin() )
      contexts << ", ";
    contexts << lag->name << " at " << lag->current_block_num << " (lag " << lag->lag();
    if ( lag->registered() )
    {
      contexts << ", lead " << lag->describe_lead();
      if ( !lag->bound.reference_context.empty() )
        contexts << " behind " << lag->bound.reference_context << " at " << lag->bound.reference;
      contexts << ", max lead " << lag->describe_max_lead();
    }
    contexts << ")";
  }
  if ( waiting_begin != lags.end() )
  {
    if ( waiting_begin != lags.begin() )
      contexts << "; ";
    contexts << std::distance( waiting_begin, lags.end() ) << " waiting for their start block: ";
    for ( auto lag = waiting_begin; lag != lags.end(); ++lag )
    {
      if ( lag != waiting_begin )
        contexts << ", ";
      contexts << lag->name << " (starts at " << lag->current_block_num + 1 << ")";
    }
  }

  ilog( "PROFILE: Massive sync context spread: ${s}; ${m}; ${n} contexts not live: ${c}",
    ( "s", spread.str() )( "m", describe_mode() )( "n", lags.size() )( "c", contexts.str() ) );
  _spread_logged_at = now;
}

} } } // namespace hive::plugins::sql_serializer
