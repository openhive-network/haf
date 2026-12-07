#pragma once

#include <hive/plugins/sql_serializer/massive_sync_lead.hpp>
#include <hive/plugins/sql_serializer/massive_sync_pacing_rule.hpp>
#include <hive/plugins/sql_serializer/massive_sync_release.hpp>
#include <hive/plugins/sql_serializer/operation_stage.hpp>

#include <fc/time.hpp>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <map>
#include <memory>
#include <optional>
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
 * The maximum lead is density-aware: a context registered with a maximum lead of N blocks may trail by N blocks
 * and by N * dense_operations_per_block operations, the rows of hafd.operations hived dumped for the blocks it trails
 * by, counted as it hands each batch to the writers (on_batch_dispatched). It exceeds its maximum lead only when it
 * exceeds both, and is within its low watermark once it is within LOW_WATERMARK_PERCENT of either. So where the chain
 * is denser than dense_operations_per_block the blocks bound the lead, and in its sparse early range the operations
 * do, and the context may trail by more blocks. Blocks dumped before this hived process started are not counted;
 * a context still behind them is bounded by the blocks alone.
 *
 * The pacing mode (pacing_rule) chooses what the lead is measured against and the maximum lead in force: in head mode
 * as above; in spread mode the block of the fastest paced context, so a context the others have left behind holds HAF
 * only once it trails the fastest by its maximum lead; in slack mode a context that keeps up with HAF's head may trail
 * by slack_factor times its maximum lead. The density allowance applies in every mode, to the lead in force.
 *
 * A context that consumes the operation stage (with stage enabled) is also held within what the stage's byte cap keeps
 * for it, in every mode: it exceeds its maximum lead too once the chunks it needs beyond the consumer that needs least
 * exceed what the cap holds beyond that one less the stage's retain margin (hive.operation_stage_leads), and is within
 * its low watermark only once within LOW_WATERMARK_PERCENT of that as well. So the stage, which ignores a consumer that
 * needs more than its cap, never ignores one the pacing holds, and the margin absorbs the batches written after a pause
 * begins. Where the cap holds no lead beyond the margin, the stage does not bound the contexts.
 *
 * A context is not paced while it processes no blocks (hive.massive_sync_contexts().processing_blocks): while it is
 * finalizing, or in a massive stage after its first, which starts near the head, where applications restore their
 * indexes before they process blocks again. Pacing waiting for such a context would only hold HAF back.
 *
 * Pacing ends, with a log line, once HAF's committed head is within release_distance blocks of the block the massive
 * sync ends at (massive_sync_release), so that HAF reaches it and starts its index phase while the applications finish;
 * the contexts are still logged. The release is checked at every poll of a pause too, so a pause ends once the batches
 * the writers were given before it bring the committed head within the distance. One object paces the whole massive
 * sync, a replay and the P2P sync it continues as, so it releases once and keeps its operation record and its pacing
 * rule's history across the switch.
 *
 * A context for which neither current_block_num nor last_active_at (the last call of its application to the API that
 * moves it) changed for stall_time, measured from when this object first read it, is not paced, with a log line, until
 * one of them changes: its application is not running, e.g. never started or crashed, whatever its stage says. A
 * context that holds a pause is behind and has blocks to process, so a running application moves it within
 * stall_time; one at the head that waits for blocks holds no pause. A context that holds a pause for max_pause without
 * a break is ignored, with a warning, until it is back within its low watermark, so an application that runs but
 * cannot keep up cannot stall hived either. The contexts are read at most once per batch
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
    // psql-massive-sync-pacing-stall-time: how long a context may not move before it is not paced; 0 paces it anyway
    std::chrono::seconds stall_time{ 10 * 60 };
    // psql-massive-sync-pacing-dense-ops-per-block: a maximum lead of N blocks also allows N times this many
    // operations; 0 bounds the lead by the blocks alone
    uint32_t dense_operations_per_block = 20;
    // psql-massive-sync-pacing-release-distance: pacing ends once HAF's head is within this many blocks of the block
    // the massive sync ends at; 0 paces to the end
    uint32_t release_distance = 2'000'000;
    // psql-massive-sync-pacing-mode and its parameters
    pacing_rule::settings rule;
    // psql-operation-stage and psql-operation-stage-cap-mb: the stage whose cap bounds the lead of its consumers
    operation_stage::settings stage;
  };

  static constexpr int64_t LOW_WATERMARK_PERCENT = 75;
  static constexpr std::chrono::milliseconds POLL_INTERVAL{ 1'000 };
  static constexpr std::chrono::seconds SPREAD_LOG_INTERVAL{ 60 };

  /// sync_target reads the block the massive sync ends at (0: not known), for pacing_settings.release_distance.
  massive_sync_pacing( std::string db_url, appbase::application& app, settings pacing_settings, massive_sync_release::target_reader sync_target );

  massive_sync_pacing( const massive_sync_pacing& ) = delete;
  massive_sync_pacing& operator=( const massive_sync_pacing& ) = delete;

  /// Reports the batch of blocks first_block .. last_block, holding operations operations, handed to the writers next.
  /// Called on the thread that calls wait_for_registered_contexts.
  void on_batch_dispatched( int64_t first_block, int64_t last_block, int64_t operations );

  /// Reports that the writers committed every batch up to block_num.
  void on_batch_dumped( uint32_t block_num );

  /// Returns once no registered context is too far behind, or hived is shutting down.
  void wait_for_registered_contexts();

private:
  struct context_lag
  {
    std::string name;
    int64_t current_block_num = 0;
    // blocks 0: registered no maximum lead, so it is not paced
    sql_serializer::max_lead max_lead;
    // the current stage; empty before the context's first iteration
    std::string stage;
    // false: finalizing or restoring its indexes, so it is not paced
    bool processing_blocks = true;
    // when its application last moved it, as PostgreSQL prints it; compared only for a change
    std::string last_active_at;
    int64_t head = 0;
    // the last block the context may be given now: head, or the operation stage's hold
    int64_t available = 0;
    // what the lead is measured against and the maximum lead in force, by the pacing mode
    pacing_rule::bound bound;
    // the operations in the blocks after current_block_num up to bound.reference; nullopt: not counted
    std::optional< int64_t > lead_operations;
    // how many blocks up to bound.reference hold bound.max_lead.operations; nullopt: not counted, or blocks only
    std::optional< int64_t > operations_lead_blocks;
    // the bytes of operation stage chunks the context needs beyond the consumer that needs least, and the most the
    // stage's cap lets it (hive.operation_stage_leads); nullopt: not a consumer, or the cap holds no lead
    int64_t stage_lead_bytes = 0;
    std::optional< int64_t > stage_max_lead_bytes;

    bool registered() const { return max_lead.blocks > 0; }
    bool paced() const { return registered() && processing_blocks; }
    int64_t lag() const { return head - current_block_num; }
    int64_t lead() const { return bound.reference - current_block_num; }
    bool exceeds( int64_t percent ) const
    {
      return bound.max_lead.exceeded_by( lead(), lead_operations, percent )
        || ( stage_max_lead_bytes && stage_lead_bytes * 100 > *stage_max_lead_bytes * percent );
    }
    pacing_rule::position position() const { return { name, current_block_num, head, available }; }
    /// e.g. "1234 blocks and 56789 operations", with ", 1500 MB of staged chunks" for a consumer the stage bounds
    std::string describe_lead() const;
    /// e.g. "1000 blocks or 20000 operations (effective 6000 blocks)": the maximum lead in force, with the blocks the
    /// operations allow, when counted, ", slack cap" when it is a slack cap, and ", at most 1700 MB of staged chunks"
    /// for a consumer the stage bounds
    std::string describe_max_lead() const;
    /// e.g. "block 5000, the last it may be given", or "block 4000, where the fastest paced context hivemind is"
    std::string describe_reference() const;
    /// e.g. "stage MASSIVE_WITH_INDEXES", or "no stage yet"
    std::string describe_stage() const;
  };

  /// e.g. "pacing mode spread (...)"
  std::string describe_mode() const;
  /// Ends pacing once head is within the release distance of the block the massive sync ends at.
  void release_if_reached( uint32_t head );
  /// Whether the context has not moved for stall_time; logs when it starts or stops being stalled.
  bool stalled( const context_lag& lag, fc::time_point now );
  bool read_lags( std::vector< context_lag >& lags );
  /// The lagging contexts that hold dumping back now; updates which contexts hold it and which are ignored.
  std::vector< context_lag > holding_contexts( const std::vector< context_lag >& lags, fc::time_point now );
  void log_pause_end( const std::vector< context_lag >& lags, const char* how );
  void log_spread( const std::vector< context_lag >& lags, fc::time_point now );

  const std::string _db_url;
  appbase::application& _app;
  const settings _settings;

  dumped_operation_counts _dumped_operations;
  pacing_rule _rule;

  const massive_sync_release _release;
  bool _released = false;

  std::unique_ptr< pqxx::connection > _conn;
  bool _reading_failed = false;
  // the operation stage's cap, once read; 0 before
  int64_t _stage_cap_bytes = 0;

  // set by the writers' rendezvous, read by the dispatching thread
  std::atomic< uint32_t > _dumped_block_num{ 0 };
  uint32_t _checked_block_num = 0;

  // the contexts holding the current pause, with when each began holding it
  std::map< std::string, fc::time_point > _holding_since;
  std::set< std::string > _ignored;
  // the registered contexts not paced because they process no blocks
  std::set< std::string > _not_processing;

  struct activity
  {
    int64_t current_block_num = 0;
    std::string last_active_at;
    // when this object first read the two as they are
    fc::time_point since;
  };
  std::map< std::string, activity > _activity;
  // the registered contexts not paced because they did not move for stall_time
  std::set< std::string > _stalled;

  bool _paused = false;
  fc::time_point _pause_start;
  context_lag _pause_cause;

  fc::time_point _spread_logged_at;
};

} } } // namespace hive::plugins::sql_serializer
