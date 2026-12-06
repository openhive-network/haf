#pragma once

#include <hive/plugins/sql_serializer/massive_sync_lead.hpp>

#include <fc/time.hpp>

#include <chrono>
#include <cstdint>
#include <deque>
#include <map>
#include <set>
#include <string>
#include <utility>

namespace hive { namespace plugins { namespace sql_serializer {

/// What massive sync pacing bounds a context's lead against (psql-massive-sync-pacing-mode).
enum class pacing_mode
{
  head,   // the last block the context may be given
  spread, // the fastest paced context, so a context only the head has left behind does not hold it
  slack   // the head, with a larger cap while the context keeps up with the head
};

/// Accepts the option values "head", "spread" and "slack"; throws std::invalid_argument otherwise.
pacing_mode parse_pacing_mode( const std::string& name );
const char* to_string( pacing_mode mode );

/**
 * The maximum lead a paced context may take, by pacing mode, and the block it is measured against:
 * - head: the context's registered maximum lead, behind the last block it may be given;
 * - spread: the registered maximum lead, behind the block of the fastest paced context, or behind the last block
 *   the context may be given when that is lower, or when the context is the fastest. So the fastest context bounds
 *   HAF, and the others are bounded by the fastest;
 * - slack: as head, but a context that keeps up with HAF's head, whose lag behind the head is no larger than at
 *   least slack_window ago, may trail by slack_factor times its maximum lead. A context read for less than
 *   slack_window does not keep up yet. During a pause the head stands still, so a context that advances keeps up.
 */
class pacing_rule
{
public:
  struct settings
  {
    // psql-massive-sync-pacing-mode
    pacing_mode mode = pacing_mode::spread;
    // psql-massive-sync-pacing-slack-window: how far back a context's lag is compared in slack mode
    std::chrono::seconds slack_window{ 10 * 60 };
    // psql-massive-sync-pacing-slack-factor: the maximum lead of a context that keeps up, in slack mode, in times its
    // registered maximum lead
    uint32_t slack_factor = 10;
  };

  /// A paced context as read from hive.massive_sync_contexts().
  struct position
  {
    std::string name;
    int64_t current_block_num = 0;
    int64_t head = 0;
    // the last block the context may be given now
    int64_t available = 0;
  };

  /// The lead a context may take now.
  struct bound
  {
    // the block the context's lead is measured against
    int64_t reference = 0;
    // spread: the context at reference; empty when reference is the last block the context may be given
    std::string reference_context;
    sql_serializer::max_lead max_lead;
    // slack: the context keeps up with the head, so max_lead is its slack cap
    bool slack = false;
  };

  explicit pacing_rule( settings rule_settings );

  pacing_mode mode() const { return _settings.mode; }
  const settings& rule_settings() const { return _settings; }

  /// The bound of context, registered with maximum lead registered, read at now; fastest is the paced context at the
  /// highest block up to HAF's head, nullptr when there is none. In slack mode it records the context's lag, so it is
  /// called once for each paced context at each reading.
  bound bound_for( const position& context, const max_lead& registered, const position* fastest, fc::time_point now );

  /// Forgets the recorded lags of the contexts not in paced.
  void keep_only( const std::set< std::string >& paced );

private:
  bool keeps_up( const std::string& name, fc::time_point now, int64_t lag );

  const settings _settings;
  // slack: each paced context's ( reading time, lag behind the head ), from the last reading at least slack_window old
  std::map< std::string, std::deque< std::pair< fc::time_point, int64_t > > > _lags;
};

} } } // namespace hive::plugins::sql_serializer
