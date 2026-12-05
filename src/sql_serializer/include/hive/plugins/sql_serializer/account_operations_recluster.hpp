#pragma once

#include <fc/time.hpp>

#include <chrono>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include <pqxx/pqxx>

namespace hive { namespace plugins { namespace sql_serializer {

struct account_operations_recluster_settings
{
  // psql-account-operations-recluster-threads: CLUSTERs running at once, each on a connection of its own; 0 disables.
  // Off by default: no measurement of a live mainnet node bounds the irreversible lag a CLUSTER causes yet.
  uint32_t max_concurrent = 0;
  // psql-account-operations-recluster-tail-percent: a partition's unclustered tail, in percent of the rows it had when
  // it was last ordered, from which it is re-clustered
  uint32_t min_tail_percent = 10;
  // psql-account-operations-recluster-min-tail-rows: and in rows, so that small partitions are not re-clustered over and over
  uint64_t min_tail_rows = 1'000'000;
  // psql-account-operations-recluster-max-lag: no CLUSTER starts while HAF's irreversible head is older than this
  std::chrono::seconds max_lag{ 10 };
  // psql-account-operations-recluster-max-partition-mb: partitions larger than this, indexes included, are left to
  // hive.split_account_operations_partition or an operator; 0 lifts the cap. A CLUSTER of 4 GB took 40 s locally, so
  // 2 GB keeps one to about 20 s, which with max_lag stays within 30 s of irreversible lag.
  uint64_t max_partition_bytes = 2048ull << 20;
  // how long a CLUSTER waits for its lock on the partition, holding back every read and write of it meanwhile
  std::chrono::milliseconds lock_timeout{ 1'000 };

  bool is_enabled() const { return max_concurrent > 0; }
};

/**
 * Which partitions of hafd.account_operations the monitor starts re-clustering at a poll, from those whose tail passed
 * the threshold (hive.account_operations_partitions_to_cluster): none while hived lags, as many as the cap leaves to
 * those that run, longest tails first, none larger than max_partition_bytes. A partition whose CLUSTER did not get its lock is retried after a delay that
 * doubles with each consecutive skip, up to MAX_RETRY_DELAY.
 */
class recluster_schedule
{
public:
  struct candidate
  {
    std::string partition;
    int64_t tail_rows = 0;
    int64_t ordered_rows = 0;
    // pg_total_relation_size of the partition
    int64_t bytes = 0;
  };

  static constexpr std::chrono::seconds FIRST_RETRY_DELAY{ 10 };
  static constexpr std::chrono::seconds MAX_RETRY_DELAY{ 10 * 60 };

  explicit recluster_schedule( const account_operations_recluster_settings& settings ) : _settings( settings ) {}

  /// lag: the age of HAF's irreversible head, none when HAF has no block yet. candidates come longest tail first.
  bool is_lagging( const std::optional< std::chrono::seconds >& lag ) const;
  /// Too large for an automatic CLUSTER to keep within the bound on hived's stall.
  bool is_too_large( const candidate& c ) const;
  std::vector< candidate > to_start( const std::vector< candidate >& candidates, const std::set< std::string >& running,
                                     const std::optional< std::chrono::seconds >& lag, fc::time_point now ) const;

  /// The CLUSTER of partition did not get its lock in time; returns its consecutive skips.
  uint32_t skipped( const std::string& partition, fc::time_point now );
  void clustered( const std::string& partition );

private:
  struct retry
  {
    uint32_t skips = 0;
    fc::time_point not_before;
  };

  const account_operations_recluster_settings _settings;
  std::map< std::string, retry > _retries;
};

/**
 * Re-clusters, while hived is live, the partitions of the partitioned hafd.account_operations whose rows inserted since
 * they were last ordered passed the threshold: each by hive.cluster_account_operations_partition, on a thread and a
 * connection of its own, at most max_concurrent at once. Each CLUSTER locks its partition alone, so reads of the
 * others go on, while those of the partition, and hived's writes into it, wait for it. poll() is called by the
 * haf_monitor thread, which runs only in live sync, so no CLUSTER starts during a massive sync.
 */
class account_operations_recluster
{
public:
  account_operations_recluster( std::string db_url, const account_operations_recluster_settings& settings );
  /// Joins the CLUSTERs, unless it is left by an exception: then they are detached, to end on their own.
  ~account_operations_recluster();

  account_operations_recluster( const account_operations_recluster& ) = delete;
  account_operations_recluster& operator=( const account_operations_recluster& ) = delete;

  /// Starts the CLUSTERs recluster_schedule allows. Errors of its queries propagate to the caller.
  void poll( pqxx::nontransaction& tx );

private:
  struct outcome
  {
    std::string partition;
    bool clustered = false;
    // by an error, rather than by a lock that was not granted in time
    bool failed = false;
  };
  struct shared_state
  {
    std::mutex mtx;
    std::vector< outcome > finished;
  };

  void join_finished();
  void log_lag( const std::optional< std::chrono::seconds >& lag );
  void log_too_large( const std::vector< recluster_schedule::candidate >& candidates );

  const std::string _db_url;
  const account_operations_recluster_settings _settings;
  recluster_schedule _schedule;
  std::shared_ptr< shared_state > _state;
  std::map< std::string, std::thread > _threads;
  bool _was_lagging = false;
  // the partitions logged as too large, so that each is logged once while it stays so
  std::set< std::string > _too_large;
};

} } } // namespace hive::plugins::sql_serializer
