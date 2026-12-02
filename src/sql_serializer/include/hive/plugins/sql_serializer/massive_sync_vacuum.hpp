#pragma once

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

#include <pqxx/pqxx>

namespace appbase
{
  class application;
}

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * Turns insert autovacuum of the tables hive.massive_sync_vacuums lists back on
 * (hive.restore_insert_autovacuum_of_irreversible), without ever waiting more than a few seconds for one of their locks:
 * a running VACUUM, ANALYZE or CREATE INDEX holds the lock its ALTER TABLE needs for as long as it runs, hours for
 * the post-replay freeze or index builds of hafd.operations. A table whose lock is not granted within
 * LOCK_TIMEOUT is logged as a warning naming the sessions holding it, and retried on a thread of its own every
 * RETRY_INTERVAL until insert autovacuum of every table is back on.
 */
class insert_autovacuum_restorer
{
public:
  /// How long each ALTER TABLE waits for its table's lock.
  static constexpr std::chrono::milliseconds LOCK_TIMEOUT{ 3'000 };
  static constexpr std::chrono::milliseconds RETRY_INTERVAL{ 30'000 };

  insert_autovacuum_restorer( std::string db_url, appbase::application& app );
  /// Stops the retries; a table they had not reset yet is reset at hived's next start.
  ~insert_autovacuum_restorer();

  insert_autovacuum_restorer( const insert_autovacuum_restorer& ) = delete;
  insert_autovacuum_restorer& operator=( const insert_autovacuum_restorer& ) = delete;

  /// Resets the tables that have insert autovacuum off, and returns whether all of them are reset. Those that are not
  /// are left to the retries. Touches no table that has it on. A failure of the statement stops hived like hived's
  /// other failed statements; a failed retry is logged and retried.
  bool restore();
  /// Stops the retries, waiting for one in progress, so they do not turn insert autovacuum back on behind a
  /// massive sync that turns it off.
  void stop_retrying();

private:
  void retry_until_restored();

  const std::string _db_url;
  appbase::application& _app;

  std::mutex _mutex;
  std::condition_variable _cv;
  bool _stopping = false;
  std::thread _thread;
};

/**
 * Vacuums the tables a massive sync fills (hive.massive_sync_vacuums) while their freshly written pages are
 * still in shared_buffers, so freezing them or marking them all-visible dirties pages that are already dirty
 * instead of writing them a second time. Insert autovacuum of these tables, which would reach the pages only
 * after they were written out, is off from construction until finish(). A table whose lock is not granted within
 * insert_autovacuum_restorer::LOCK_TIMEOUT at construction keeps its insert autovacuum; the passes vacuum it all the same.
 *
 * A pass runs on its own thread and connection each time the writers' committed batches have grown the tables
 * by settings::span_mb, or when that is 0 by 1/PASS_SPAN_FRACTION of shared_buffers, since the last pass; a pass that is still running when more batches
 * are committed covers them all in the next one, so the writers never wait for it.
 * Rows an open snapshot (an application's, or another writer's still running transaction) can still see are
 * left unmarked by a pass. Nothing is lost: VACUUM skips only the pages the visibility map already has, so the
 * next pass, the final one of finish(), the freeze hived requests after a sync that dropped the indexes, or
 * insert autovacuum once it is back on revisits them. For the same
 * reason the first pass of a sync also covers what an interrupted earlier one left unmarked.
 */
class massive_sync_vacuum
{
public:
  struct settings
  {
    // psql-massive-sync-vacuum: false leaves the vacuums and the tables' autovacuum settings to PostgreSQL
    bool enabled = true;
    // psql-massive-sync-vacuum-span-mb: MB the tables grow between passes; 0 takes the span from shared_buffers
    uint32_t span_mb = 0;
  };

  // Without settings::span_mb, a pass's span is this fraction of shared_buffers, shared with the indexes and the other tables' pages.
  static constexpr int64_t PASS_SPAN_FRACTION = 4;

  /// Stops restorer's retries, turns insert autovacuum of the tables off and starts the vacuum thread.
  massive_sync_vacuum( std::string db_url, appbase::application& app, std::shared_ptr< insert_autovacuum_restorer > restorer, settings vacuum_settings );
  /// Cancels a pass in progress and stops the thread. Without finish(), insert autovacuum stays off
  /// until hived's next start restores it.
  ~massive_sync_vacuum();

  massive_sync_vacuum( const massive_sync_vacuum& ) = delete;
  massive_sync_vacuum& operator=( const massive_sync_vacuum& ) = delete;

  /// Reports that the writers committed every batch up to block_num. Never waits for a pass.
  void on_batch_dumped( uint32_t block_num );

  /// Stops the thread, runs a last pass over what the earlier ones left unless hived is shutting down,
  /// and turns insert autovacuum back on with insert_autovacuum_restorer::restore(). A failed last pass is logged
  /// and left to autovacuum.
  void finish();

private:
  void run();
  void stop();
  void connect_if_needed();
  void drop_connection();
  void vacuum( uint32_t block_num, bool whatever_the_span );

  const std::string _db_url;
  appbase::application& _app;
  const std::shared_ptr< insert_autovacuum_restorer > _restorer;
  const settings _settings;

  std::mutex _mutex;
  std::condition_variable _cv;
  uint32_t _dumped_block_num = 0;
  bool _requested = false;
  bool _stopping = false;
  // set and reset by the vacuum thread under _mutex, so stop() can cancel its query
  std::unique_ptr< pqxx::connection > _conn;

  // used by the vacuum thread, and by finish() once it is stopped
  int64_t _pages_at_last_pass = 0;
  int64_t _span_pages = 0;
  int64_t _block_size = 0;

  std::thread _thread;
};

} } } // namespace hive::plugins::sql_serializer
