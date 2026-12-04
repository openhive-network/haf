#pragma once

#include <fc/time.hpp>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include <pqxx/pqxx>

namespace appbase
{
  class application;
}

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * Keeps a massive sync from leaving behind the application contexts registered with
 * hive.app_set_massive_sync_pacing: before a batch of blocks is handed to the writers, it holds the calling
 * thread, and with it hived's block application, while a context trails the head committed by
 * hive.end_massive_sync by more than its maximum lead. The pause ends once every such context is within
 * LOW_WATERMARK_PERCENT of its maximum lead. The contexts are those not in their live stage, attached or detached, read with
 * hive.massive_sync_contexts(), which also returns those that registered no maximum lead.
 *
 * The lead is measured against the last block the context may be given now: the committed head, which applications
 * can process, or for a consumer the operation stage holds back the last staged chunk boundary below it
 * (hive.operation_stage_hold, at most 19,999 blocks behind the head; a consumer that read past it on its own is
 * measured from the head). So a pause never waits for blocks the context cannot be given yet, and the head stays
 * within the maximum lead plus that hold. The batches already handed to the
 * writers when a pause begins are still written, so the head can overshoot the maximum lead by them.
 *
 * A context that holds a pause for max_pause without a break is ignored, with a warning, until it is back within its
 * low watermark, so a stopped application cannot stall hived. The contexts are read at most once per batch
 * committed since the last reading, and every POLL_INTERVAL during a pause, on a connection of its own;
 * a reading that fails is logged and does not pause.
 *
 * From the same readings, every context not live, registered or not, is logged in a PROFILE line with its lag
 * behind the committed head and the spread between the slowest and the fastest of those from block 1 to that head:
 * those at block 0 have processed no block yet, and those past the head wait for their start block, so they are listed
 * apart. At most once per SPREAD_LOG_INTERVAL, and at every pause start and end.
 */
class massive_sync_pacing
{
public:
  struct settings
  {
    // psql-massive-sync-pacing: false ignores every registration
    bool enabled = true;
    // psql-massive-sync-pacing-max-pause: how long a context may hold a pause before it is ignored
    std::chrono::seconds max_pause{ 30 * 60 };
  };

  static constexpr int64_t LOW_WATERMARK_PERCENT = 75;
  static constexpr std::chrono::milliseconds POLL_INTERVAL{ 1'000 };
  static constexpr std::chrono::seconds SPREAD_LOG_INTERVAL{ 60 };

  massive_sync_pacing( std::string db_url, appbase::application& app, settings pacing_settings );

  massive_sync_pacing( const massive_sync_pacing& ) = delete;
  massive_sync_pacing& operator=( const massive_sync_pacing& ) = delete;

  /// Reports that the writers committed every batch up to block_num.
  void on_batch_dumped( uint32_t block_num );

  /// Returns once no registered context is too far behind, or hived is shutting down.
  void wait_for_registered_contexts();

private:
  struct context_lag
  {
    std::string name;
    int64_t current_block_num = 0;
    // 0: registered no maximum lead, so it is not paced
    int64_t max_lead = 0;
    int64_t head = 0;
    // the last block the context may be given now: head, or the operation stage's hold
    int64_t available = 0;

    bool paced() const { return max_lead > 0; }
    int64_t lag() const { return head - current_block_num; }
    int64_t lead() const { return available - current_block_num; }
    int64_t low_watermark() const { return max_lead * LOW_WATERMARK_PERCENT / 100; }
  };

  bool read_lags( std::vector< context_lag >& lags );
  /// The lagging contexts that hold dumping back now; updates which contexts hold it and which are ignored.
  std::vector< context_lag > holding_contexts( const std::vector< context_lag >& lags, fc::time_point now );
  void log_pause_end( const std::vector< context_lag >& lags, const char* how );
  void log_spread( const std::vector< context_lag >& lags, fc::time_point now );

  const std::string _db_url;
  appbase::application& _app;
  const settings _settings;

  std::unique_ptr< pqxx::connection > _conn;
  bool _reading_failed = false;

  // set by the writers' rendezvous, read by the dispatching thread
  std::atomic< uint32_t > _dumped_block_num{ 0 };
  uint32_t _checked_block_num = 0;

  // the contexts holding the current pause, with when each began holding it
  std::map< std::string, fc::time_point > _holding_since;
  std::set< std::string > _ignored;

  bool _paused = false;
  fc::time_point _pause_start;
  context_lag _pause_cause;

  fc::time_point _spread_logged_at;
};

} } } // namespace hive::plugins::sql_serializer
