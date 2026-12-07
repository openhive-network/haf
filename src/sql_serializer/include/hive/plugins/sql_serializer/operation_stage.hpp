#pragma once

#include <fc/time.hpp>

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <pqxx/pqxx>

typedef struct pg_conn PGconn;
typedef struct pg_cancel PGcancel;

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * hived's stager of the shared operation stage (src/hive_fork_manager/operation_stage.sql). It loads, ahead of the
 * consumers (the contexts that called hive.app_attach_staged_operations and are not live, attached or detached), the
 * 10,000-block chunks of hafd.operations they are about to read, and drops the chunks every consumer has passed, as
 * hive.operation_stage_next_chunk and hive.operation_stage_release decide under the byte cap. It serves the consumers'
 * massive sync, not hived's: it runs the same while hived is in a massive sync or live, and once no consumer is left
 * it drops every chunk.
 *
 * A chunk is loaded in the transaction that creates it, by COPY FREEZE streamed from a second connection, as the
 * copy-back of hafd.account_operations is, so its rows are frozen from the start. A DROP waits at most DROP_LOCK_TIMEOUT
 * for the chunk's readers; a chunk it cannot lock is dropped by a later step.
 *
 * A chunk can be loaded only once HAF has dumped all its blocks, so a consumer that keeps up with HAF would always reach a
 * chunk before it is staged. While there are consumers, HAF is not live and its consistent block moved within
 * HOLD_STALL_TIMEOUT, the stager holds hive.operation_stage_hold_key() on its control connection, and the consumers are
 * given blocks only up to the last staged chunk boundary below HAF's head (hive.operation_stage_hold), at most 19,999
 * blocks behind it; massive sync pacing measures their lead from there. A stopped or failed stager drops the lock with
 * its connection, so it never holds the consumers back.
 *
 * Every COVERAGE_LOG_INTERVAL it logs, per consumer, how many of its attaches since the last line the stage covered and
 * how many fell back to hafd.operations, and the same since hived started (hive.operation_stage_take_coverage).
 *
 * A step runs every STEP_INTERVAL on a thread and connections of its own, so the writers, in massive sync or live,
 * never wait for it. Without consumers, once every chunk is dropped, a step only reads the consumers and logs nothing
 * but the coverage of the attaches left. A failed step is logged and its connections dropped; the next step retries,
 * and an application finds no chunk meanwhile.
 */
class operation_stage
{
public:
  struct settings
  {
    // psql-operation-stage: false never stages
    bool enabled = true;
    // psql-operation-stage-cap-mb: MB the chunks may take; 0 takes CAP_PERCENT of shared_buffers
    uint32_t cap_mb = 0;
  };

  static constexpr int64_t CAP_PERCENT = 3;
  // the stage covers the chunks up to this many blocks past the fastest consumer's
  static constexpr int32_t LOOKAHEAD_BLOCKS = 20'000;
  // hysteresis: an ignored consumer is retained again only once it needs this many blocks' worth of chunks less than
  // the cap, or no more than the consumer that needs least; more than massive sync pacing's band of a 100,000-block
  // max lead (25,000 blocks), so a consumer paced within it is not retained and ignored by turns. Massive sync pacing
  // also holds a paced consumer within this margin under the cap (hive.operation_stage_leads), so that the stage never
  // ignores it for trailing as far as its max lead lets it
  static constexpr int32_t RETAIN_MARGIN_BLOCKS = 30'000;
  static constexpr std::chrono::milliseconds DROP_LOCK_TIMEOUT{ 1'000 };
  static constexpr std::chrono::seconds STEP_INTERVAL{ 2 };
  // HAF's consistent block not moving for this long (a replay stopped at its last block, a long pacing pause) ends the
  // hold, so the consumers can reach it
  static constexpr std::chrono::seconds HOLD_STALL_TIMEOUT{ 30 };
  static constexpr std::chrono::seconds COVERAGE_LOG_INTERVAL{ 60 };

  /// Starts the stager's thread.
  operation_stage( std::string db_url, settings stage_settings );
  /// Cancels a step in progress and stops the thread, leaving the chunks for the consumers to use on the next start.
  ~operation_stage();

  operation_stage( const operation_stage& ) = delete;
  operation_stage& operator=( const operation_stage& ) = delete;

  /// The bytes the chunks may take under stage_settings: its cap_mb, or with 0 CAP_PERCENT of shared_buffers.
  static int64_t cap_bytes( const settings& stage_settings, pqxx::transaction_base& tx );

private:
  struct pg_connection_closer
  {
    void operator()( PGconn* conn ) const;
  };
  using pg_connection_ptr = std::unique_ptr< PGconn, pg_connection_closer >;
  struct pg_cancel_freer
  {
    void operator()( PGcancel* cancel ) const;
  };
  using pg_cancel_ptr = std::unique_ptr< PGcancel, pg_cancel_freer >;

  void run();
  void stop();
  bool stopping();
  void step();
  /// The control connection, and with for_loading the two connections a load streams the rows between.
  void connect_if_needed( bool for_loading );
  void drop_connections();
  void read_cap();
  /// Takes or releases hive.operation_stage_hold_key() as the consumers and HAF's sync call for.
  void update_hold( bool has_consumers );
  void log_coverage();
  /// Whether it dropped every chunk it tried to.
  bool release();
  void load_chunk( int32_t first_block );
  /// _ignored as an SQL TEXT[] literal.
  std::string ignored_array( pqxx::transaction_base& tx ) const;

  const std::string _db_url;
  const settings _settings;

  std::mutex _mutex;
  std::condition_variable _cv;
  bool _stopping = false;
  // set and reset by the stager's thread under _mutex, so stop() can cancel their queries
  std::unique_ptr< pqxx::connection > _conn;
  pg_connection_ptr _target;
  pg_connection_ptr _source;
  pg_cancel_ptr _target_cancel;
  pg_cancel_ptr _source_cancel;

  // used by the stager's thread only
  int64_t _cap_bytes = 0;
  // some consumers were read at the last step
  bool _active = false;
  // the consumers not retained under the cap at the last step, by name
  std::vector< std::string > _ignored;
  // no consumers were read, and no chunk was left, at the last step: until a consumer appears, a step drops nothing
  bool _released = false;
  // _conn holds hive.operation_stage_hold_key()
  bool _holding = false;
  int64_t _head = -1;
  fc::time_point _head_moved_at;
  fc::time_point _coverage_logged_at;
  // per consumer, the attaches the stage covered and those that fell back, since hived started
  std::map< std::string, std::pair< int64_t, int64_t > > _coverage;

  std::thread _thread;
};

} } } // namespace hive::plugins::sql_serializer
