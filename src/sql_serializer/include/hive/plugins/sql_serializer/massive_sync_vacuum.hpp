#pragma once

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
 * Vacuums the tables a massive sync fills (hive.massive_sync_vacuums) while their freshly written pages are
 * still in shared_buffers, so freezing them or marking them all-visible dirties pages that are already dirty
 * instead of writing them a second time. Insert autovacuum of these tables, which would reach the pages only
 * after they were written out, is off from construction until finish().
 *
 * A pass runs on its own thread and connection each time the writers' committed batches have grown the tables
 * by 1/PASS_SPAN_FRACTION of shared_buffers since the last pass; a pass that is still running when more batches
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
  // A pass's span is this fraction of shared_buffers, shared with the indexes and the other tables' pages.
  static constexpr int64_t PASS_SPAN_FRACTION = 4;

  /// Turns insert autovacuum of the tables off and starts the vacuum thread.
  massive_sync_vacuum( std::string db_url, appbase::application& app );
  /// Cancels a pass in progress and stops the thread. Without finish(), insert autovacuum stays off
  /// until hived's next start restores it.
  ~massive_sync_vacuum();

  massive_sync_vacuum( const massive_sync_vacuum& ) = delete;
  massive_sync_vacuum& operator=( const massive_sync_vacuum& ) = delete;

  /// Reports that the writers committed every batch up to block_num. Never waits for a pass.
  void on_batch_dumped( uint32_t block_num );

  /// Stops the thread, runs a last pass over what the earlier ones left unless hived is shutting down,
  /// and turns insert autovacuum back on. A failed last pass is logged and left to autovacuum; a failure to turn
  /// insert autovacuum back on stops hived like hived's other failed statements.
  void finish();

private:
  void run();
  void stop();
  void connect_if_needed();
  void drop_connection();
  void vacuum( uint32_t block_num, bool whatever_the_span );

  const std::string _db_url;
  appbase::application& _app;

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

/// Turns insert autovacuum of the tables hive.massive_sync_vacuums lists back on.
/// hived calls it at start, as a massive sync that crashed or was killed leaves it off.
void restore_insert_autovacuum_of_irreversible( const std::string& db_url, appbase::application& app );

} } } // namespace hive::plugins::sql_serializer
