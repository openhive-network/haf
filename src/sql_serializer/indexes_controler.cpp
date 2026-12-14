#include <cstdint>
#include <hive/plugins/sql_serializer/container_data_writer.h>
#include <hive/plugins/sql_serializer/copy_stream.hpp>
#include <hive/plugins/sql_serializer/indexes_controler.h>
#include <hive/plugins/sql_serializer/queries_commit_data_processor.h>
#include <hive/plugins/sql_serializer/indexes_interruptor.h>
#include <hive/plugins/sql_serializer/vacuum_cleaner.h>

#include <appbase/application.hpp>

#include <fc/io/json.hpp>
#include <fc/io/sstream.hpp>
#include <fc/log/logger.hpp>
#include <fc/thread/thread.hpp>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <exception>
#include <future>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>
#include <set>
#include <vector>
#include <map>
#include <regex>
#include <stdexcept>
#include <string_view>

#include <sys/statvfs.h>

#include <libpq-fe.h>

namespace hive { namespace plugins { namespace sql_serializer {

namespace {
std::string db_url_with_app(const std::string& db_url, const char* app_name)
{
  const std::string app_kv = std::string("application_name=") + app_name;
  if (db_url.find("application_name=") != std::string::npos)
    return db_url;
  const bool is_uri = db_url.rfind("postgres://", 0) == 0 || db_url.rfind("postgresql://", 0) == 0;
  if (is_uri)
  {
    const char sep = (db_url.find('?') == std::string::npos) ? '?' : '&';
    return db_url + sep + app_kv;
  }
  return db_url + " " + app_kv;
}

std::string db_url_as_user(const std::string& db_url, const char* user)
{
  const std::string user_kv = std::string("user=") + user;
  const bool is_uri = db_url.rfind("postgres://", 0) == 0 || db_url.rfind("postgresql://", 0) == 0;
  if (is_uri)
  {
    // URI format: replace existing user or add to query params
    std::regex user_regex(R"(([?&])user=[^&]*)");
    if (std::regex_search(db_url, user_regex))
      return std::regex_replace(db_url, user_regex, std::string("$1") + user_kv);
    const char sep = (db_url.find('?') == std::string::npos) ? '?' : '&';
    return db_url + sep + user_kv;
  }
  else return db_url + " " + user_kv; // Key-value format: append
}

std::string db_url_with_hived_app(const std::string& db_url)
{
  return db_url_with_app(db_url, "hived_index");
}

std::string db_url_with_hived_app_as_haf_maintainer(const std::string& db_url)
{
  return db_url_with_hived_app(db_url_as_user(db_url, "haf_maintainer"));
}

// The directory of the tablespace that holds hafd.account_operations; data_directory needs haf_maintainer.
const std::string ACCOUNT_OPERATIONS_TABLESPACE_PATH =
  "SELECT COALESCE( NULLIF( pg_tablespace_location( COALESCE( NULLIF( c.reltablespace, 0 ), d.dattablespace ) ), '' ),"
  " current_setting( 'data_directory' ) ) AS path"
  " FROM pg_class c, pg_database d WHERE c.oid = 'hafd.account_operations'::regclass AND d.datname = current_database()";

// Sets hive.account_operations_reorder_free_space of the session for hive.account_operations_reorder_space_suffices,
// unless it is already set for the database or role. PostgreSQL may run where hived cannot see its files,
// then the reorder goes unchecked.
void set_account_operations_reorder_free_space(pqxx::nontransaction& tx, const std::string& maintainer_db_url)
{
  const pqxx::result preset = tx.exec("SELECT NULLIF( current_setting( 'hive.account_operations_reorder_free_space', TRUE ), '' ) AS free");
  if (!preset[0]["free"].is_null())
  {
    ilog("Free space for the reorder of hafd.account_operations is set to ${free}, not measured", ("free", preset[0]["free"].as<std::string>()));
    return;
  }

  std::string path;
  {
    pqxx::connection conn(maintainer_db_url);
    pqxx::nontransaction maintainer_tx(conn);
    path = maintainer_tx.exec(ACCOUNT_OPERATIONS_TABLESPACE_PATH)[0]["path"].as<std::string>();
  }

  struct statvfs fs;
  if (statvfs(path.c_str(), &fs) != 0)
  {
    wlog("Not checking the free space for the reorder of hafd.account_operations: hived cannot see ${path}: ${e}",
      (path)("e", std::strerror(errno)));
    return;
  }

  const uint64_t free_bytes = static_cast<uint64_t>(fs.f_bavail) * fs.f_frsize;
  ilog("Free space for the reorder of hafd.account_operations in ${path}: ${free} bytes", (path)("free", free_bytes));
  tx.exec_params("SELECT set_config( 'hive.account_operations_reorder_free_space', $1, FALSE )", std::to_string(free_bytes));
}

void log_index_restore_notice(const std::string& table_name, const std::string& session, std::string_view message)
{
  while (!message.empty() && (message.back() == '\n' || message.back() == '\r'))
    message.remove_suffix(1);
  if (message.rfind("WARNING", 0) == 0)
    wlog("Index restore of ${table_name} (${session}): ${message}", (table_name)(session)("message", std::string(message)));
  else
    ilog("Index restore of ${table_name} (${session}): ${message}", (table_name)(session)("message", std::string(message)));
}

// Writes the NOTICEs and WARNINGs of an index restore session to hived's log, one line each, tagged with the table
// and the session, so that each index build's start and end lines tell which connection built it.
// Terse verbosity leaves out the CONTEXT lines that PL/pgSQL adds to every RAISE.
void log_index_restore_notices(pqxx::connection& conn, const std::string& table_name, const std::string& session)
{
  conn.set_verbosity(pqxx::error_verbosity::terse);
  conn.set_notice_handler([table_name, session](pqxx::zview notice) noexcept
  {
    log_index_restore_notice(table_name, session, notice);
  });
}

// Copies the reordered hafd.account_operations back by COPY ... FREEZE (copy_back_account_operations), or, when it is
// partitioned, sorts its ranges into their partitions by COPY ... FREEZE (copy_account_operations_ranges), unless
// hive.account_operations_copyback is already set for the database or role, e.g. to 'insert'.
void set_account_operations_copyback(pqxx::nontransaction& tx)
{
  const pqxx::result preset = tx.exec("SELECT NULLIF( current_setting( 'hive.account_operations_copyback', TRUE ), '' ) AS method");
  if (!preset[0]["method"].is_null())
  {
    ilog("The copy-back of the reordered hafd.account_operations is set to ${method}", ("method", preset[0]["method"].as<std::string>()));
    return;
  }
  tx.exec("SELECT set_config( 'hive.account_operations_copyback', 'copy', FALSE )");
}

using pg_connection_ptr = std::unique_ptr<PGconn, decltype(&PQfinish)>;
using pg_result_ptr = std::unique_ptr<PGresult, decltype(&PQclear)>;

const std::string COPYBACK_SESSION = "copy-back";

// session names the connection in the log lines of its NOTICEs and WARNINGs; it must outlive the connection.
pg_connection_ptr connect_for_copyback(const std::string& db_url, const std::string& session = COPYBACK_SESSION)
{
  pg_connection_ptr conn(PQconnectdb(db_url.c_str()), &PQfinish);
  if (PQstatus(conn.get()) != CONNECTION_OK)
    throw std::runtime_error("Cannot connect for the copy of hafd.account_operations (" + session + "): " + std::string(PQerrorMessage(conn.get())));
  PQsetErrorVerbosity(conn.get(), PQERRORS_TERSE);
  PQsetNoticeProcessor(conn.get(), [](void* session, const char* message)
  {
    log_index_restore_notice("hafd.account_operations", *static_cast<const std::string*>(session), message);
  }, const_cast<std::string*>(&session));
  return conn;
}

pg_result_ptr exec_for_copyback(PGconn* conn, const std::string& sql, ExecStatusType expected)
{
  pg_result_ptr result(PQexec(conn, sql.c_str()), &PQclear);
  if (PQresultStatus(result.get()) != expected)
    throw std::runtime_error("The copy of hafd.account_operations failed in `" + sql + "': " + PQerrorMessage(conn));
  return result;
}

// Streams one sorted table of the reorder from source into the truncated hafd.account_operations on target,
// in binary, row by row as PostgreSQL sends them. Returns the number of rows copied.
int64_t stream_sorted_account_operations(PGconn* source, PGconn* target, const std::string& sorted_table)
{
  exec_for_copyback(source, "COPY " + sorted_table + " TO STDOUT (FORMAT binary)", PGRES_COPY_OUT);
  exec_for_copyback(target, "COPY hafd.account_operations FROM STDIN (FORMAT binary, FREEZE)", PGRES_COPY_IN);
  return stream_copy_rows(source, target,
    "Reading " + sorted_table + " for the copy-back of hafd.account_operations",
    "Writing " + sorted_table + " back into hafd.account_operations");
}

bool is_account_operations_range_sorted(PGconn* source, const std::string& sorted_table)
{
  const char* const values[] = { sorted_table.c_str() };
  const pg_result_ptr result(
    PQexecParams(source, "SELECT hive.is_account_operations_range_sorted( $1 )", 1, nullptr, values, nullptr, nullptr, 0), &PQclear);
  if (PQresultStatus(result.get()) != PGRES_TUPLES_OK)
    throw std::runtime_error("Checking whether " + sorted_table + " is sorted for the copy-back of hafd.account_operations failed: " + PQerrorMessage(source));
  return std::string_view(PQgetvalue(result.get(), 0, 0)) == "t";
}

const std::chrono::milliseconds COPYBACK_SORT_POLL_INTERVAL{ 250 };

// Waits on the idle source connection until the sort has committed sorted_table. Fails once sort_ended is set
// while the table is not sorted: the sort failed, as one that returns has sorted every range. Returns the time waited.
fc::microseconds wait_until_account_operations_range_sorted(PGconn* source, const std::string& sorted_table, const std::atomic<bool>& sort_ended)
{
  const auto start_time = fc::time_point::now();
  for (;;)
  {
    // read before the check, so that a sort that ended had committed each range the check can see
    const bool ended = sort_ended.load();
    if (is_account_operations_range_sorted(source, sorted_table))
      return fc::time_point::now() - start_time;
    if (ended)
      throw std::runtime_error("The sort of hafd.account_operations ended before " + sorted_table + " was sorted");
    std::this_thread::sleep_for(COPYBACK_SORT_POLL_INTERVAL);
  }
}

// Copies the sorted hafd.account_operations back, which hive.proc_restore_indexes left to its caller, in one
// transaction (hive.start_account_operations_copyback): COPY FREEZE needs to be a top-level statement in the
// transaction that truncated the table, which a PL/pgSQL procedure cannot run. The rows are read on a second
// connection. It starts once the heap is staged and streams each range as soon as it is sorted, until
// sort_ended, set once the sort returns or fails; hive.start_account_operations_copyback lifts the session's
// timeouts, idle-in-transaction's included, for the transaction idle while it waits for the sort. A failure
// rolls the copy-back back, leaving the table as it was before.
void copy_back_account_operations(const std::string& db_url, const std::atomic<bool>& sort_ended)
{
  const auto start_time = fc::time_point::now();
  const pg_connection_ptr target = connect_for_copyback(db_url);
  const pg_connection_ptr source = connect_for_copyback(db_url);
  // a synchronized scan could start in the middle of a sorted table
  exec_for_copyback(source.get(), "SET synchronize_seqscans = off", PGRES_COMMAND_OK);

  exec_for_copyback(target.get(), "BEGIN", PGRES_COMMAND_OK);
  const pg_result_ptr sorted_tables = exec_for_copyback(target.get(), "SELECT hive.start_account_operations_copyback()", PGRES_TUPLES_OK);
  int64_t copied = 0;
  fc::microseconds waited_for_sort;
  for (int i = 0; i < PQntuples(sorted_tables.get()); ++i)
  {
    const std::string sorted_table = PQgetvalue(sorted_tables.get(), i, 0);
    waited_for_sort += wait_until_account_operations_range_sorted(source.get(), sorted_table, sort_ended);
    copied += stream_sorted_account_operations(source.get(), target.get(), sorted_table);
  }
  exec_for_copyback(target.get(), "SELECT hive.end_account_operations_copyback( " + std::to_string(copied) + " )", PGRES_TUPLES_OK);
  const pg_result_ptr commit = exec_for_copyback(target.get(), "COMMIT", PGRES_COMMAND_OK);
  if (std::string_view(PQcmdStatus(commit.get())) != "COMMIT")
    throw std::runtime_error("The copy-back of hafd.account_operations was rolled back: " + std::string(PQcmdStatus(commit.get())));

  ilog("PROFILE: Copied ${rows} sorted rows of ${tables} tables back into hafd.account_operations by COPY FREEZE: ${t}s, ${w}s of them waiting for the sort",
    ("rows", copied)("tables", PQntuples(sorted_tables.get()))("t", (fc::time_point::now() - start_time).to_seconds())("w", waited_for_sort.to_seconds()));
}

// Sorts the staged ranges of hafd.account_operations on the restore's connection, alongside its helpers, while
// copy_back_account_operations streams the sorted ones back on connections of its own, so that the copy-back of
// the first ranges overlaps the sort of the later ones. Throws the sort's error, else the copy-back's.
void sort_and_copy_back_account_operations(pqxx::nontransaction& tx, const std::string& db_url)
{
  std::atomic<bool> sort_ended{ false };
  auto copy_back = std::async(std::launch::async, [&db_url, &sort_ended]() { copy_back_account_operations(db_url, sort_ended); });
  std::exception_ptr sort_error;
  try
  {
    tx.exec("CALL hive.proc_do_account_operations_reorder_steps( 'sort' );");
  }
  catch (const std::exception&)
  {
    sort_error = std::current_exception();
  }
  sort_ended = true;

  if (sort_error)
  {
    try
    {
      copy_back.get();
    }
    catch (const std::exception& e)
    {
      wlog("The copy-back of hafd.account_operations failed with its sort: ${e}", ("e", e.what()));
    }
    std::rethrow_exception(sort_error);
  }
  copy_back.get();
}

// Sorts one staged range of the reorder of the partitioned hafd.account_operations into the table it becomes a
// partition from, in one transaction on target (hive.start/end_account_operations_range_copy), by COPY ... FREEZE fed
// from source, which sorts the range, row by row as PostgreSQL sends them. Returns the number of rows copied, or
// nothing once no range is left. A failure rolls the range back, leaving it to be copied again.
std::optional<int64_t> copy_account_operations_range(PGconn* source, PGconn* target)
{
  exec_for_copyback(target, "BEGIN", PGRES_COMMAND_OK);
  const pg_result_ptr range = exec_for_copyback(target,
    "SELECT arg, source_query, target_table FROM hive.start_account_operations_range_copy()", PGRES_TUPLES_OK);
  if (PQntuples(range.get()) == 0)
  {
    exec_for_copyback(target, "ROLLBACK", PGRES_COMMAND_OK);
    return std::nullopt;
  }
  const std::string arg = PQgetvalue(range.get(), 0, 0);
  const std::string target_table = PQgetvalue(range.get(), 0, 2);

  exec_for_copyback(source, "COPY ( " + std::string(PQgetvalue(range.get(), 0, 1)) + " ) TO STDOUT (FORMAT binary)", PGRES_COPY_OUT);
  exec_for_copyback(target, "COPY " + target_table + " FROM STDIN (FORMAT binary, FREEZE)", PGRES_COPY_IN);
  const int64_t copied = stream_copy_rows(source, target,
    "Sorting range " + arg + " of hafd.account_operations", "Writing range " + arg + " of hafd.account_operations into " + target_table);
  exec_for_copyback(target, "SELECT hive.end_account_operations_range_copy( " + arg + ", " + std::to_string(copied) + " )", PGRES_TUPLES_OK);
  const pg_result_ptr commit = exec_for_copyback(target, "COMMIT", PGRES_COMMAND_OK);
  if (std::string_view(PQcmdStatus(commit.get())) != "COMMIT")
    throw std::runtime_error("The copy of range " + arg + " of hafd.account_operations was rolled back: " + std::string(PQcmdStatus(commit.get())));
  return copied;
}

// Sorts the staged ranges of the partitioned hafd.account_operations into the tables they become its partitions
// from, which hive.proc_restore_indexes left to its caller, by streams pairs of connections at once, each copying one
// range after another (copy_account_operations_range): each range has a table of its own, created in the
// transaction that copies it, so each is written by COPY FREEZE, frozen and with the visibility map set, and none
// waits for another. Once a stream fails, the others stop after their current range; throws the first failure.
void copy_account_operations_ranges(const std::string& db_url, int streams)
{
  const auto start_time = fc::time_point::now();
  std::atomic<bool> failed{ false };
  std::atomic<int64_t> copied{ 0 };
  std::atomic<int> ranges{ 0 };
  std::vector<std::future<void>> workers;
  for (int i = 0; i < streams; ++i)
    workers.push_back(std::async(std::launch::async, [&db_url, &failed, &copied, &ranges, session = "range copy " + std::to_string(i + 1)]()
    {
      try
      {
        const pg_connection_ptr target = connect_for_copyback(db_url, session);
        const pg_connection_ptr source = connect_for_copyback(db_url, session);
        while (!failed)
        {
          const std::optional<int64_t> range_rows = copy_account_operations_range(source.get(), target.get());
          if (!range_rows)
            break;
          copied += *range_rows;
          ++ranges;
        }
      }
      catch (const std::exception&)
      {
        failed = true;
        throw;
      }
    }));

  std::exception_ptr first_error;
  for (auto& worker : workers)
  {
    try
    {
      worker.get();
    }
    catch (const std::exception& e)
    {
      if (first_error)
        wlog("Another stream of the sort of hafd.account_operations' ranges failed too: ${e}", ("e", e.what()));
      else
        first_error = std::current_exception();
    }
  }
  if (first_error)
    std::rethrow_exception(first_error);

  ilog("PROFILE: Sorted ${rows} rows of ${ranges} ranges of hafd.account_operations into its partitions-to-be by COPY FREEZE on ${streams} streams: ${t}s",
    ("rows", copied.load())("ranges", ranges.load())(streams)("t", (fc::time_point::now() - start_time).to_seconds()));
}

// Lets the waiter on the promise go on once set(), or once destroyed unset, e.g. by a failure before.
class restore_lock_signal
{
public:
  explicit restore_lock_signal(std::shared_ptr<std::promise<void>> promise) : _promise(std::move(promise)) {}
  restore_lock_signal(const restore_lock_signal&) = delete;
  restore_lock_signal& operator=(const restore_lock_signal&) = delete;
  ~restore_lock_signal() { set(); }

  void set()
  {
    const std::shared_ptr<std::promise<void>> promise = std::move(_promise);
    if (promise)
      promise->set_value();
  }

private:
  std::shared_ptr<std::promise<void>> _promise;
};

const std::chrono::seconds INDEX_BUILD_SAMPLE_INTERVAL = std::chrono::seconds(5);

// Samples the index builds of a table on a connection of its own (hive.index_build_samples) while the table's
// indexes are restored, and logs a line for each build once it ends: the most parallel workers it ran with, the heap
// blocks its scan covered, and the share of its leader's and workers' samples spent waiting for I/O. A line is tagged
// with the session that ran the build, once the session told its backend (name_session). The builds still running
// when the sampler stops are logged then. Sampling stops at its first failure, which does not fail the restore.
class index_build_sampler
{
public:
  index_build_sampler() = default;
  index_build_sampler(const index_build_sampler&) = delete;
  index_build_sampler& operator=(const index_build_sampler&) = delete;

  ~index_build_sampler()
  {
    {
      std::lock_guard<std::mutex> lock(_mutex);
      _stopping = true;
    }
    _stop.notify_all();
    if (_thread.joinable())
      _thread.join();
  }

  void start(const std::string& db_url, const std::string& table_name)
  {
    _thread = std::thread([this, db_url, table_name]() { run(db_url, table_name); });
  }

  void name_session(int backend_pid, const std::string& session)
  {
    std::lock_guard<std::mutex> lock(_mutex);
    _sessions[backend_pid] = session;
  }

private:
  struct build
  {
    std::string index_name;
    std::string relation;
    fc::time_point first_seen;
    fc::time_point last_seen;
    int max_workers = 0;
    int64_t samples = 0;
    int64_t session_samples = 0;
    int64_t io_waits = 0;
    int64_t blocks_total = 0;
    int64_t blocks_done = 0;
  };

  void run(const std::string& db_url, const std::string& table_name)
  {
    std::map<int, build> builds;
    try
    {
      pqxx::connection conn(db_url);
      pqxx::nontransaction tx(conn);
      while (!wait_for_stop(INDEX_BUILD_SAMPLE_INTERVAL))
        sample(tx, table_name, builds);
    }
    catch (const std::exception& e)
    {
      wlog("Not sampling the index builds of ${table_name} any more: ${e}", (table_name)("e", e.what()));
    }
    for (const auto& [pid, b] : builds)
      log_build(table_name, pid, b);
  }

  bool wait_for_stop(std::chrono::seconds interval)
  {
    std::unique_lock<std::mutex> lock(_mutex);
    return _stop.wait_for(lock, interval, [this]() { return _stopping; });
  }

  void sample(pqxx::nontransaction& tx, const std::string& table_name, std::map<int, build>& builds)
  {
    const fc::time_point now = fc::time_point::now();
    const pqxx::result rows = tx.exec_params("SELECT * FROM hive.index_build_samples( $1 )", table_name);
    std::set<int> seen;
    for (const auto& row : rows)
    {
      const int pid = row["pid"].as<int>();
      const std::string index_name = row["index_name"].is_null() ? std::string() : row["index_name"].as<std::string>();
      const std::string relation = row["relation"].as<std::string>();
      const int64_t blocks_total = row["blocks_total"].is_null() ? 0 : row["blocks_total"].as<int64_t>();
      const int64_t blocks_done = row["blocks_done"].is_null() ? 0 : row["blocks_done"].as<int64_t>();
      seen.insert(pid);

      auto it = builds.find(pid);
      // the session went on to another build between two samples
      if (it != builds.end() && (it->second.index_name != index_name || it->second.relation != relation
                                 || (index_name.empty() && blocks_done < it->second.blocks_done)))
      {
        log_build(table_name, pid, it->second);
        builds.erase(it);
        it = builds.end();
      }
      if (it == builds.end())
      {
        build b;
        b.index_name = index_name;
        b.relation = relation;
        b.first_seen = now;
        it = builds.emplace(pid, std::move(b)).first;
      }

      build& b = it->second;
      const int workers = row["workers"].as<int>();
      b.last_seen = now;
      b.max_workers = std::max(b.max_workers, workers);
      ++b.samples;
      b.session_samples += 1 + workers;
      b.io_waits += row["io_waits"].as<int>();
      b.blocks_total = std::max(b.blocks_total, blocks_total);
      b.blocks_done = std::max(b.blocks_done, blocks_done);
    }

    for (auto it = builds.begin(); it != builds.end();)
    {
      if (seen.count(it->first))
      {
        ++it;
        continue;
      }
      log_build(table_name, it->first, it->second);
      it = builds.erase(it);
    }
  }

  void log_build(const std::string& table_name, int pid, const build& b)
  {
    std::string session;
    {
      std::lock_guard<std::mutex> lock(_mutex);
      const auto it = _sessions.find(pid);
      session = it == _sessions.end() ? "pid " + std::to_string(pid) : it->second;
    }
    const std::string built = b.index_name.empty() ? "an index" : b.index_name;
    const int64_t io_wait_percent = b.session_samples > 0 ? 100 * b.io_waits / b.session_samples : 0;
    ilog("Index restore of ${table_name} (${session}): build of ${built} on ${relation}: ${workers} parallel workers launched (most sampled), "
         "${blocks_done} of ${blocks_total} heap blocks scanned, waiting for I/O in ${io_wait_percent}% of its sessions' samples, "
         "sampled ${samples} times over ${seconds}s",
      (table_name)(session)(built)("relation", b.relation)("workers", b.max_workers)("blocks_done", b.blocks_done)
      ("blocks_total", b.blocks_total)(io_wait_percent)("samples", b.samples)("seconds", (b.last_seen - b.first_seen).to_seconds()));
  }

  std::thread _thread;
  std::mutex _mutex;
  std::condition_variable _stop;
  bool _stopping = false;
  std::map<int, std::string> _sessions;
};

// Runs hive.proc_help_restore_indexes on connections of its own and joins them when destroyed.
// A helper that fails loses no work: the restore it helps does what the helper left uncommitted.
class index_restore_helpers
{
public:
  index_restore_helpers() = default;
  index_restore_helpers(const index_restore_helpers&) = delete;
  index_restore_helpers& operator=(const index_restore_helpers&) = delete;

  ~index_restore_helpers()
  {
    for (auto& thread : _threads)
      thread.join();
  }

  // sampler, which tags the log lines of the helpers' builds, must outlive the helpers' threads.
  void start(const std::string& db_url, const std::string& table_name, int count, index_build_sampler& sampler)
  {
    for (int i = 0; i < count; ++i)
      _threads.emplace_back([db_url, table_name, session = "helper " + std::to_string(i + 1), &sampler]()
      {
        try
        {
          pqxx::connection conn(db_url);
          log_index_restore_notices(conn, table_name, session);
          sampler.name_session(conn.backendpid(), session);
          pqxx::nontransaction tx(conn);
          const auto start_time = fc::time_point::now();
          tx.exec("CALL hive.proc_help_restore_indexes( " + tx.quote(table_name) + " );");
          ilog("Index restore of ${table_name} (${session}): helper done in ${t}s",
            (table_name)(session)("t", (fc::time_point::now() - start_time).to_seconds()));
        }
        catch (const std::exception& e)
        {
          wlog("A helper of the index restore of ${table_name} (${session}) failed, the restore does its work instead: ${e}",
            (table_name)(session)("e", e.what()));
        }
      });
  }

private:
  std::vector<std::thread> _threads;
};

// Kinds accepted by hive.app_request_table_vacuum, see hafd.vacuum_requests.
std::string vacuum_command_prefix(const std::string& kind)
{
  static const std::map<std::string, std::string> commands = {
    { "full", "VACUUM FULL ANALYZE " },
    { "vacuum", "VACUUM (ANALYZE) " },
    { "analyze", "ANALYZE " },
    { "freeze", "VACUUM (FREEZE, ANALYZE) " }
  };
  const auto it = commands.find(kind);
  if (it == commands.end())
    throw std::invalid_argument("Unknown vacuum kind: " + kind);
  return it->second;
}

// A 'full' request for a table that an application writes in every long transaction is rarely granted its
// lock within VACUUM_LOCK_TIMEOUT, so the wait doubles with every consecutive skip, and once the request has
// been skipped for long enough, hived waits for the lock however long the sessions queued behind it wait.
const std::chrono::milliseconds MAX_ESCALATED_LOCK_TIMEOUT = std::chrono::seconds(60);
const std::chrono::seconds UNLIMITED_LOCK_WAIT_AFTER = std::chrono::minutes(30);

std::chrono::milliseconds vacuum_request_lock_timeout(int64_t skip_count, std::chrono::seconds skipped_for)
{
  if (skipped_for >= UNLIMITED_LOCK_WAIT_AFTER)
    return std::chrono::milliseconds::zero();
  std::chrono::milliseconds lock_timeout = VACUUM_LOCK_TIMEOUT;
  for (int64_t i = 0; i < skip_count && lock_timeout < MAX_ESCALATED_LOCK_TIMEOUT; ++i)
    lock_timeout *= 2;
  return std::min(lock_timeout, MAX_ESCALATED_LOCK_TIMEOUT);
}

// $1 and $2 are index_build_deferral's finalizing_head_distance and max_deferral in seconds.
const std::string MISSING_INDEX_BUILDS = "hive.missing_index_builds($1::integer, $2::integer * interval '1 second')";

// A deferral that goes on is logged again at this interval, a change of the finalizing contexts at once.
const fc::microseconds DEFERRAL_LOG_INTERVAL = fc::minutes(10);

const fc::microseconds POLL_INTERVAL = fc::seconds(10);
const fc::microseconds MIN_RECONNECT_DELAY = fc::seconds(1);
const fc::microseconds MAX_RECONNECT_DELAY = fc::seconds(60);

void sleep_unless_interrupted(appbase::application& app, fc::microseconds duration)
{
  const fc::time_point wake_up = fc::time_point::now() + duration;
  while (!app.is_interrupt_request() && fc::time_point::now() < wake_up)
    fc::usleep(std::min(fc::microseconds(fc::seconds(1)), wake_up - fc::time_point::now()));
}

// libpqxx reports most lost connections as broken_connection, but a query cut off
// mid-flight can surface as another pqxx error with the connection already closed.
bool is_connection_lost(const pqxx::connection& conn, const std::exception& e)
{
  return dynamic_cast<const pqxx::broken_connection*>(&e) != nullptr || !conn.is_open();
}

// Must be called from a catch block; reports a lost connection as broken_connection.
void rethrow_if_connection_lost(const pqxx::connection& conn, const std::exception& e)
{
  if (dynamic_cast<const pqxx::broken_connection*>(&e) != nullptr)
    throw;
  if (!conn.is_open())
    throw pqxx::broken_connection(e.what());
}

// A failed CREATE INDEX CONCURRENTLY leaves behind an invalid index.
// Drop it and reset status so the poller retries on the next cycle.
void reset_failed_index(pqxx::nontransaction& tx, const std::string& table_name, const std::string& index_constraint_name)
{
  std::string schema = table_name.substr(0, table_name.find('.'));
  std::string drop_cmd = "DROP INDEX IF EXISTS " + schema + "." + index_constraint_name + ";";
  wlog("Dropping invalid index after failed creation: ${cmd}", ("cmd", drop_cmd));
  tx.exec(drop_cmd);
  std::string reset_status =
    "UPDATE hafd.indexes_constraints SET status = 'missing' WHERE index_constraint_name ='" + index_constraint_name + "';";
  wlog("Resetting index status to missing for retry: ${index}", ("index", index_constraint_name));
  tx.exec(reset_status);
}

struct index_builds_state
{
  std::mutex mtx;
  std::set<std::string> finished_tables;
  // index_constraint_name -> table_name of builds whose connection was lost before
  // their 'creating' status could be reset; the monitor resets them once it can.
  std::map<std::string, std::string> indexes_to_reset;
};

bool may_start_index_build(pqxx::nontransaction& tx, const index_build_deferral& deferral, const std::string& table_name, const std::string& index_constraint_name)
{
  return !tx.exec_params(
    "SELECT 1 FROM " + MISSING_INDEX_BUILDS + " WHERE table_name = $3 AND index_constraint_name = $4 AND deferred_by IS NULL",
    deferral.finalizing_head_distance, deferral.max_deferral.count(), table_name, index_constraint_name).empty();
}

void build_missing_indexes(const std::string& db_url, const std::string& table_name, const index_build_deferral& deferral, index_builds_state& state)
{
  std::string thread_name = table_name;
  if (thread_name.size() > 16)
    thread_name.resize(16);
  fc::set_thread_name(thread_name.c_str());
  fc::thread::current().set_name(thread_name);

  try
  {
    pqxx::connection conn(db_url);
    pqxx::nontransaction tx(conn);
    pqxx::result data = tx.exec_params(
      "SELECT index_constraint_name, command FROM " + MISSING_INDEX_BUILDS + " WHERE table_name = $3 AND deferred_by IS NULL",
      deferral.finalizing_head_distance, deferral.max_deferral.count(), table_name);
    for (const auto& index : data) //iterate over missing indexes and create them concurrently
    {
      std::string index_constraint_name = index["index_constraint_name"].as<std::string>();
      try
      {
        // an earlier build of this table may have run long enough for a context to start finalizing
        if (!may_start_index_build(tx, deferral, table_name, index_constraint_name))
        {
          ilog("Not starting the creation of index ${index} now: it is deferred while contexts are finalizing.", ("index", index_constraint_name));
          continue;
        }
        // the command with CONCURRENTLY, or, of a partitioned table, its partitions' concurrent builds and the attach
        const pqxx::result commands = tx.exec_params(
          "SELECT hive.concurrent_index_build_commands( $1, $2, $3 ) AS command", table_name, index_constraint_name, index["command"].as<std::string>());
        std::string update_table =
          "UPDATE hafd.indexes_constraints SET status = 'creating' WHERE index_constraint_name ='" + index_constraint_name + "';";
        ilog("SQL: ${update_table}",(update_table));
        tx.exec(update_table);
        auto start_time = fc::time_point::now();
        for (const auto& row : commands)
        {
          const std::string command = row["command"].as<std::string>();
          ilog("Creating index: ${command}", (command));
          tx.exec(command);
        }
        auto end_time = fc::time_point::now();
        fc::microseconds index_creation_duration = end_time - start_time;
        ilog("Finished creating index for table: ${table_name} in ${duration} seconds", (table_name)("duration", index_creation_duration.to_seconds()));
        tx.exec("UPDATE hafd.indexes_constraints SET status = 'created' WHERE index_constraint_name ='"+index_constraint_name+"';");
      }
      catch (const std::exception& e)
      {
        elog("Error while creating index: ${e}", ("e", e.what()));
        if (is_connection_lost(conn, e))
        {
          std::lock_guard g(state.mtx);
          state.indexes_to_reset[index_constraint_name] = table_name;
          throw;
        }
        try
        {
          reset_failed_index(tx, table_name, index_constraint_name);
        }
        catch (const std::exception& cleanup_error)
        {
          elog("Error during index cleanup after failed creation: ${e}", ("e", cleanup_error.what()));
        }
      }
    }
    ilog("Finished creating all indexes for table: ${table_name}", (table_name));
    try
    {
      ilog("Analyzing table: ${table_name}", (table_name) );
      std::string analyze_table = "ANALYZE " + table_name + ";";
      tx.exec(analyze_table);
    }
    catch (const std::exception& e)
    {
       elog("Error while analyzing table: ${e}", ("e", e.what()));
    }
  }
  catch (const std::exception& e)
  {
    wlog("Index creation for table ${table_name} stopped: ${e}. Its remaining indexes will be retried on a later poll.", (table_name)("e", e.what()));
  }

  std::lock_guard g(state.mtx);
  state.finished_tables.insert(table_name);
  ilog("Thread for table: ${table_name} has been marked for deletion", (table_name));
}

// Owns the index build threads started by the monitor. Builds share their state
// by shared_ptr, so when the monitor exits by exception they are detached rather
// than joined: a long CREATE INDEX CONCURRENTLY must not delay the shutdown request.
class index_build_threads
{
public:
  index_build_threads() : _state(std::make_shared<index_builds_state>()) {}
  index_build_threads(const index_build_threads&) = delete;
  index_build_threads& operator=(const index_build_threads&) = delete;

  ~index_build_threads()
  {
    const bool unwinding = std::uncaught_exceptions() > 0;
    for (auto& [table_name, thread] : _threads)
    {
      if (!thread.joinable())
        continue;
      if (unwinding)
      {
        wlog("Leaving index creation for table ${table_name} running in the background.", (table_name));
        thread.detach();
      }
      else
      {
        ilog("Joining thread for table: ${table_name}", ("table_name", table_name));
        thread.join();
      }
    }
  }

  bool is_running(const std::string& table_name) const
  {
    const auto it = _threads.find(table_name);
    return it != _threads.end() && it->second.joinable();
  }

  void start(std::string db_url, const std::string& table_name, const index_build_deferral& deferral)
  {
    _threads[table_name] = std::thread([state = _state, db_url = std::move(db_url), table_name, deferral]()
    {
      build_missing_indexes(db_url, table_name, deferral, *state);
    });
  }

  void join_finished()
  {
    std::lock_guard g(_state->mtx);
    for (const auto& table_name : _state->finished_tables)
    {
      if (_threads[table_name].joinable())
      {
        ilog("Joining thread for table: ${table_name}", ("table_name", table_name));
        _threads[table_name].join();
      }
      _threads.erase(table_name);
    }
    _state->finished_tables.clear();
  }

  std::map<std::string, std::string> indexes_to_reset() const
  {
    std::lock_guard g(_state->mtx);
    return _state->indexes_to_reset;
  }

  void index_was_reset(const std::string& index_constraint_name)
  {
    std::lock_guard g(_state->mtx);
    _state->indexes_to_reset.erase(index_constraint_name);
  }

private:
  std::shared_ptr<index_builds_state> _state;
  std::map<std::string, std::thread> _threads; // Used only by the monitor thread
};

void reset_interrupted_index_builds(pqxx::connection& conn, pqxx::nontransaction& tx)
{
  try
  {
    dlog("Resetting indexes creation states before polling loop...");
    tx.exec("UPDATE hafd.indexes_constraints SET status = 'missing' WHERE status = 'creating';");
  }
  catch (const std::exception& e)
  {
    rethrow_if_connection_lost(conn, e);
    elog("Error while resetting indexes creation states: ${e}", ("e", e.what()));
  }
}

void reset_indexes_of_lost_builds(pqxx::connection& conn, pqxx::nontransaction& tx, index_build_threads& builds)
{
  for (const auto& [index_constraint_name, table_name] : builds.indexes_to_reset())
  {
    try
    {
      reset_failed_index(tx, table_name, index_constraint_name);
      builds.index_was_reset(index_constraint_name);
    }
    catch (const std::exception& e)
    {
      rethrow_if_connection_lost(conn, e);
      elog("Error while resetting index ${index} after its build lost the database connection: ${e}", ("index", index_constraint_name)("e", e.what()));
    }
  }
}

void process_vacuum_requests(pqxx::connection& conn, pqxx::nontransaction& tx)
{
  dlog("Checking for table vacuum requests...");
  try
  {
    // 'full' rewrites the table and drops its visibility map, so it must precede any other kind on the same table.
    pqxx::result data = tx.exec(
      "SELECT schema_name, table_name, kind, skip_count, "
      "COALESCE(EXTRACT(EPOCH FROM NOW()::timestamp - first_skip_time)::bigint, 0) AS skipped_for_seconds "
      "FROM hafd.vacuum_requests WHERE status = 'requested' "
      "ORDER BY schema_name, table_name, kind <> 'full', kind;"
    );
    dlog("Found ${count} tables with vacuum requests.", ("count", data.size()));

    std::string locked_table;
    for (const auto& record : data)
    {
      std::string schema_name;
      std::string table_name;
      std::string kind;
      try
      {
        schema_name = record["schema_name"].as<std::string>();
        table_name = record["table_name"].as<std::string>();
        kind = record["kind"].as<std::string>();
        std::string qualified_table_name = tx.quote_name(schema_name) + "." + tx.quote_name(table_name);
        std::string vacuum_command = vacuum_command_prefix(kind) + qualified_table_name;

        // A skipped 'full' must stay ahead of the table's other kinds, so they wait for the next poll too.
        if (qualified_table_name == locked_table)
        {
          dlog("Postponed ${vacuum_command} until ${table} is unlocked", (vacuum_command)("table", qualified_table_name));
          continue;
        }

        const int64_t skip_count = record["skip_count"].as<int64_t>();
        const std::chrono::seconds skipped_for(record["skipped_for_seconds"].as<int64_t>());
        const std::chrono::milliseconds lock_timeout = vacuum_request_lock_timeout(skip_count, skipped_for);

        ilog("Performing vacuum: ${vacuum_command} (lock wait ${t} ms, 0 = unlimited)", (vacuum_command)("t", lock_timeout.count()));
        auto start_time = fc::time_point::now();
        if (!vacuum_unless_locked(tx, vacuum_command, lock_timeout))
        {
          locked_table = qualified_table_name;
          tx.exec_params(
            "UPDATE hafd.vacuum_requests SET skip_count = skip_count + 1, first_skip_time = COALESCE(first_skip_time, NOW()) "
            "WHERE schema_name = $1 AND table_name = $2 AND kind = $3",
            schema_name,
            table_name,
            kind
          );
          wlog("Vacuum request ${vacuum_command} has now been skipped ${n} times in a row, over ${s} seconds",
            (vacuum_command)("n", skip_count + 1)("s", skipped_for.count()));
          continue;
        }
        auto end_time = fc::time_point::now();
        fc::microseconds vacuum_duration = end_time - start_time;
        ilog("Vacuumed table: ${schema}.${table} in ${duration} seconds, after ${n} skips over ${s} seconds",
          ("schema", schema_name)("table", table_name)("duration", vacuum_duration.to_seconds())("n", skip_count)("s", skipped_for.count()));

        tx.exec_params(
          "UPDATE hafd.vacuum_requests SET status = 'vacuumed', last_vacuumed_time = NOW(), error_message = NULL, skip_count = 0, first_skip_time = NULL "
          "WHERE schema_name = $1 AND table_name = $2 AND kind = $3",
          schema_name,
          table_name,
          kind
        );
        ilog("Updated vacuum status for table: ${schema}.${table}", ("schema", schema_name)("table", table_name));
      }
      catch (const std::exception& e)
      {
        rethrow_if_connection_lost(conn, e);
        elog("Error while vacuuming table: ${schema}.${table}: ${e}", ("schema", schema_name)("table", table_name)("e", e.what()));

        try
        {
          std::string error_msg = e.what();

          tx.exec_params(
            "UPDATE hafd.vacuum_requests SET status = 'failed', error_message = $1, skip_count = 0, first_skip_time = NULL "
            "WHERE schema_name = $2 AND table_name = $3 AND kind = $4",
            error_msg,
            schema_name,
            table_name,
            kind
          );
        }
        catch (const std::exception& update_error)
        {
          rethrow_if_connection_lost(conn, update_error);
          elog("Error while updating vacuum failure status for table ${schema}.${table}: ${e}", ("schema", schema_name)("table", table_name)("e", update_error.what()));
        }
      }
    }
  }
  catch (const std::exception& e)
  {
    rethrow_if_connection_lost(conn, e);
    elog("Error while checking for vacuum requests: ${e}", ("e", e.what()));
  }
}

// Logs the deferred builds when the finalizing contexts change, and again every DEFERRAL_LOG_INTERVAL
// while they stay the same, rather than at every poll.
class index_build_deferral_log
{
public:
  void report(const std::string& finalizing_contexts, const std::vector<std::string>& deferred_indexes)
  {
    if (deferred_indexes.empty())
    {
      if (!_finalizing_contexts.empty())
        ilog("No index build is deferred any more by finalizing contexts.");
      _finalizing_contexts.clear();
      return;
    }

    const fc::time_point now = fc::time_point::now();
    if (finalizing_contexts == _finalizing_contexts && now - _logged_at < DEFERRAL_LOG_INTERVAL)
      return;

    ilog("Deferring CREATE INDEX CONCURRENTLY of ${indexes} while these contexts are finalizing: ${contexts}",
      ("indexes", fc::json::to_string(deferred_indexes))("contexts", finalizing_contexts));
    _finalizing_contexts = finalizing_contexts;
    _logged_at = now;
  }

private:
  std::string _finalizing_contexts;
  fc::time_point _logged_at;
};

// Start a build for each table with missing indexes that hive.missing_index_builds does not defer
void start_missing_index_builds(pqxx::connection& conn, pqxx::nontransaction& tx, index_build_threads& builds, const std::string& db_url,
                                const index_build_deferral& deferral, index_build_deferral_log& deferral_log)
{
  try
  {
    dlog("Executing query to find tables with missing indexes...");
    pqxx::result data = tx.exec_params(
      "SELECT table_name, index_constraint_name, array_to_string(deferred_by, ', ') AS deferred_by FROM " + MISSING_INDEX_BUILDS,
      deferral.finalizing_head_distance, deferral.max_deferral.count());
    dlog("Query executed. Found ${count} missing indexes.", ("count", data.size()));

    std::set<std::string> tables_to_build;
    std::vector<std::string> deferred_indexes;
    std::string finalizing_contexts;
    for (const auto& record : data)
    {
      if (record["deferred_by"].is_null())
      {
        tables_to_build.insert(record["table_name"].as<std::string>());
        continue;
      }
      deferred_indexes.push_back(record["index_constraint_name"].as<std::string>());
      finalizing_contexts = record["deferred_by"].as<std::string>();
    }
    deferral_log.report(finalizing_contexts, deferred_indexes);

    for (const auto& table_name : tables_to_build) //iterate over tables with missing indexes
    {
      dlog("Processing table: ${table_name}", ("table_name", table_name));
      if (builds.is_running(table_name))
      {
        ilog("A thread is already running for table: ${table_name}", ("table_name", table_name));
        continue; //check the next table
      }

      ilog("NOTE: Starting a new thread to create indexes for table: ${table_name}", ("table_name", table_name));
      builds.start(db_url, table_name, deferral);
    } //end for tables with missing indexes
    dlog("Finished polling for tables with missing indexes, sleep for 10s.");
  }
  catch (const std::exception& e)
  {
    rethrow_if_connection_lost(conn, e);
    elog("Error while checking for missing indexes: ${e}", ("e", e.what()));
  }
}

void recluster_account_operations_partitions(pqxx::connection& conn, pqxx::nontransaction& tx, account_operations_recluster& recluster)
{
  try
  {
    recluster.poll(tx);
  }
  catch (const std::exception& e)
  {
    rethrow_if_connection_lost(conn, e);
    elog("Error while checking the partitions of hafd.account_operations to re-cluster: ${e}", ("e", e.what()));
  }
}

}

massive_index_policy parse_massive_index_policy( const std::string& name )
{
  if ( name == to_string( massive_index_policy::drop_all ) )
    return massive_index_policy::drop_all;
  if ( name == to_string( massive_index_policy::keep_monotonic ) )
    return massive_index_policy::keep_monotonic;
  throw std::invalid_argument( "Unknown massive index policy: " + name + ", expected drop-all or keep-monotonic" );
}

const char* to_string( massive_index_policy policy )
{
  switch ( policy )
  {
    case massive_index_policy::drop_all:
      return "drop-all";
    case massive_index_policy::keep_monotonic:
      return "keep-monotonic";
  }
  throw std::invalid_argument( "Unknown massive index policy" );
}

indexes_controler::indexes_controler( std::string db_url, uint32_t psql_index_threshold, uint32_t monitor_retry_budget_seconds, massive_index_policy index_policy, index_build_deferral build_deferral, account_operations_recluster_settings recluster_settings, appbase::application& app )
: _db_url( std::move(db_url) )
, _psql_index_threshold( psql_index_threshold )
, _monitor_retry_budget_seconds( monitor_retry_budget_seconds )
, _index_policy( index_policy )
, _build_deferral( build_deferral )
, _recluster_settings( recluster_settings )
// Index builds and vacuums of the haf_monitor thread run as haf_maintainer, a superuser, whose
// queries only a superuser may cancel.
, _interruptor(db_url_with_hived_app_as_haf_maintainer(_db_url), app)
, theApp( app )
{
}

bool
indexes_controler::are_any_indexes_missing() const {
    bool are_any_indexes_missing = false;
    queries_commit_data_processor dropped_indexes_checker(
               _db_url
            , "Check if indexes are dropped"
            , "consist"
            , [&are_any_indexes_missing](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {

                pqxx::result data = tx.exec("select hive.are_any_indexes_missing() as _result;");
                FC_ASSERT( !data.empty(), "No response from database" );
                FC_ASSERT( data.size() == 1, "Wrong data size" );
                const auto& record = data[0];
                are_any_indexes_missing = record[ "_result" ].as<bool>();
                return data_processor::data_processing_status();
            }
            , nullptr
            , theApp
    );

    dropped_indexes_checker.trigger(data_processor::data_chunk_ptr(), 0);
    dropped_indexes_checker.join();

    return are_any_indexes_missing;
}

void
indexes_controler::disable_indexes_depends_on_blocks( uint32_t number_of_blocks_to_insert ) {
  if (theApp.is_interrupt_request())
    return;

  bool dropping_indexes = number_of_blocks_to_insert > _psql_index_threshold;
  if (!dropping_indexes)
  {
    ilog( "Number of blocks to add is less than threshold for disabling indexes. Indexes won't be dropped. ${n}<${t}",("n", number_of_blocks_to_insert )("t", _psql_index_threshold ) );
    return;
  }

  ilog( "Number of blocks to sync is greater than threshold for disabling indexes. Indexes will be dropped with policy ${p}. ${n}<${t}",("p", to_string( _index_policy ))("n", number_of_blocks_to_insert )("t", _psql_index_threshold ) );
  auto processor = start_commit_sql(false, std::string( "hive.disable_indexes_of_irreversible( '" ) + to_string( _index_policy ) + "' )", "disable indexes" );
  processor->join();
  ilog( "All irreversible blocks tables indexes are dropped" );
}

void
indexes_controler::enable_indexes() {
  if (theApp.is_interrupt_request())
    return;

  if ( !are_any_indexes_missing() ) {
      ilog( "Indexes already created" );
      return;
  }

  ilog( "Restoring HAF indexes..." );
  fc::time_point restore_indexes_start_time = fc::time_point::now();

  // The other tables' builds are capped beside the reorder of hafd.account_operations, the longest restore,
  // once its restore holds its lock (hive.claim_index_build_slot): until then, they would not be.
  auto account_operations_lock_taken = std::make_shared< std::promise< void > >();
  std::future< void > account_operations_restore_started = account_operations_lock_taken->get_future();
  auto restore_account_operations_idxs = start_restore_indexes( "hafd.account_operations", "account_operations indexes", account_operations_lock_taken );
  account_operations_restore_started.wait();

  auto restore_blocks_idxs = start_restore_indexes( "hafd.blocks", "blocks indexes" );
  auto restore_irreversible_idxs = start_restore_indexes( "hafd.hive_state", "hive_state indexes" );
  auto restore_transactions_idxs = start_restore_indexes( "hafd.transactions", "transactions indexes" );
  auto restore_transactions_sigs_idxs = start_restore_indexes( "hafd.transactions_multisig", "transactions_multisig indexes" );
  auto restore_operations_idxs = start_restore_indexes( "hafd.operations", "operations indexes" );
  auto restore_accounts_idxs = start_restore_indexes( "hafd.accounts", "accounts indexes" );
  auto restore_applied_hardforks_idxs = start_restore_indexes( "hafd.applied_hardforks", "applied_hardforks indexes" );

  join_processors(
    *restore_blocks_idxs,
    *restore_irreversible_idxs,
    *restore_transactions_idxs,
    *restore_transactions_sigs_idxs,
    *restore_operations_idxs,
    *restore_account_operations_idxs,
    *restore_accounts_idxs,
    *restore_applied_hardforks_idxs
  );

  vacuum_account_operations();
  request_freeze_of_irreversible();

  fc::time_point cluster_start_time = fc::time_point::now();
  fc::microseconds restore_indexes_time = cluster_start_time - restore_indexes_start_time;
  ilog( "PROFILE: Restored HAF table indexes: ${t}s", ("t",restore_indexes_time.to_seconds()) );
}

void
indexes_controler::vacuum_account_operations() {
  if (theApp.is_interrupt_request())
    return;

  // The reorder (hive.proc_reorder_account_operations or CLUSTER) rewrites hafd.account_operations
  // without a visibility map and the table is insert-only,
  // so autovacuum would not build one for weeks; until then every index-only scan fetches heap rows.
  // Its COPY FREEZE copy-back (copy_back_account_operations), or of the ranges of the partitioned table
  // (copy_account_operations_ranges), writes the rows frozen with the map set, so the vacuum skips them.
  // VACUUM cannot run inside a transaction, hence it is issued here instead of in hive.restore_indexes.
  // ANALYZE rides along: it replaces the one hive.recluster_account_operations_if_index_dropped ran after CLUSTER.
  const std::string vacuum_command = "VACUUM (FREEZE, ANALYZE) hafd.account_operations";
  ilog("Performing vacuum: ${vacuum_command}", (vacuum_command));
  pqxx::connection conn(db_url_with_hived_app(_db_url));
  pqxx::nontransaction tx(conn);
  const auto start_time = fc::time_point::now();
  tx.exec(vacuum_command);
  fc::microseconds vacuum_duration = fc::time_point::now() - start_time;
  ilog("PROFILE: Vacuumed hafd.account_operations: ${t}s", ("t", vacuum_duration.to_seconds()));
}

void
indexes_controler::request_freeze_of_irreversible() {
  if (theApp.is_interrupt_request())
    return;

  // Only queued: haf_monitor runs the VACUUM (FREEZE, ANALYZE) online, so serving need not wait for it.
  auto processor = start_commit_sql( true, "hive.request_freeze_of_irreversible()", "freeze requests of irreversible tables" );
  processor->join();
}

bool
indexes_controler::disable_constraints( uint32_t number_of_blocks_to_insert ) {
  if (theApp.is_interrupt_request())
    return false;

  if ( number_of_blocks_to_insert <= _psql_index_threshold )
  {
    ilog( "Number of blocks to add is less than threshold for disabling constraints. Constraints won't be dropped. ${n}<=${t}",("n", number_of_blocks_to_insert )("t", _psql_index_threshold ) );
    return false;
  }

  auto processor = start_commit_sql(false, "hive.disable_fk_of_irreversible()", "disable fk-s" );
  processor->join();
  ilog( "All irreversible blocks tables foreign keys are dropped" );
  return true;
}

void
indexes_controler::enable_constrains() {
  if (theApp.is_interrupt_request())
    return;

  ilog("Restoring HAF constraints...");
  fc::time_point restore_constraints_start_time = fc::time_point::now();

  auto restore_irreversible_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.hive_state' )", "hive_state foreign keys" );
  auto restore_transactions_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.transactions' )", "transactions foreign keys" );
  auto restore_transactions_sigs_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.transactions_multisig' )", "transactions_multisig foreign keys" );
  auto restore_operations_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.operations' )", "operations foreign keys" );
  auto restore_account_operations_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.account_operations' )", "account_operations foreign keys" );
  auto restore_accounts_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.accounts' )", "accounts foreign keys" );
  auto restore_applied_hardforks_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.applied_hardforks' )", "applied_hardforks foreign keys" );

  join_processors(
    *restore_irreversible_fks,
    *restore_transactions_fks,
    *restore_transactions_sigs_fks,
    *restore_operations_fks,
    *restore_account_operations_fks,
    *restore_accounts_fks,
    *restore_applied_hardforks_fks
  );

  auto restore_blocks_fks = start_commit_sql( true, "hive.restore_foreign_keys( 'hafd.blocks' )", "blocks foreign keys" );
  restore_blocks_fks->join();

  fc::microseconds restore_constraints_time = fc::time_point::now() - restore_constraints_start_time;
  ilog( "PROFILE: Restored HAF constraints: ${t}s", ("t",restore_constraints_time.to_seconds()) );
}

// hive.proc_restore_indexes commits after each statement, so it is CALLed on an autocommit connection
// instead of in the transaction of a queries_commit_data_processor. lock_taken, when given, is set once the
// restore holds hive.index_restore_lock_key, or once it fails before.
std::unique_ptr<data_processor>
indexes_controler::start_restore_indexes( const std::string& table_name, std::string objects_name, std::shared_ptr< std::promise< void > > lock_taken ) {
  ilog("Creating ${objects_name}...", ("objects_name", objects_name ) );

  const std::string query = "CALL hive.proc_restore_indexes( '" + table_name + "' );";
  std::string description = "Query processor: `" + query + "'";
  auto processor = std::make_unique< data_processor >( description, "index_ctrl",
                                                       [db_url=db_url_with_hived_app(_db_url), maintainer_db_url=db_url_with_hived_app_as_haf_maintainer(_db_url),
                                                        is_account_operations=( table_name == "hafd.account_operations" ), table_name, lock_taken,
                                                        query, objects_name=std::move(objects_name), description](const data_processor::data_chunk_ptr&) -> data_processor::data_processing_status
  {
    ilog("Attempting to execute query: `${query}`...", ("query", query ) );
    const auto start_time = fc::time_point::now();
    restore_lock_signal lock_signal( lock_taken );
    // declared before the helpers, so that it logs their last builds once they are joined
    index_build_sampler sampler;
    // declared before the connection, so that its close releases the lock that ends the helpers before they are joined
    index_restore_helpers helpers;
    pqxx::connection conn(db_url);
    log_index_restore_notices( conn, table_name, "restore" );
    sampler.name_session( conn.backendpid(), "restore" );
    sampler.start( db_url, table_name );
    pqxx::nontransaction tx(conn);
    if ( is_account_operations )
    {
      set_account_operations_reorder_free_space( tx, maintainer_db_url );
      set_account_operations_copyback( tx );
    }
    // taken before the helpers start: a helper returns when no session holds it
    tx.exec_params( "SELECT pg_advisory_lock( hive.index_restore_lock_key( $1 ) )", table_name );
    lock_signal.set();
    const int helper_count = tx.exec_params( "SELECT hive.index_restore_helpers( $1, $2 ) AS helpers",
      table_name, static_cast<int>( std::thread::hardware_concurrency() ) )[0]["helpers"].as<int>();
    if ( helper_count > 0 )
      ilog( "Restoring the indexes of ${table_name} with ${helper_count} helper connections", (table_name)(helper_count) );
    helpers.start( db_url, table_name, helper_count, sampler );
    tx.exec( query );
    const std::string copyback_state = is_account_operations
      ? tx.exec( "SELECT COALESCE( hive.account_operations_copyback_state(), '' ) AS state" )[0]["state"].as<std::string>()
      : std::string();
    if ( copyback_state == "sorting" || copyback_state == "pending" )
    {
      // the helpers sort alongside, then wait: this session still holds the lock
      sort_and_copy_back_account_operations( tx, db_url );
      tx.exec( query );
    }
    else if ( copyback_state == "copying" )
    {
      // the partitioned table's ranges, one stream for this session and each helper, which wait meanwhile
      copy_account_operations_ranges( db_url, helper_count + 1 );
      tx.exec( query );
    }
    ilog(
      "${d} Creating of ${mod_type} done in ${time} ms",
      ("d", description) ("mod_type", objects_name) ("time", (fc::time_point::now() - start_time).count() / 1000.0 )
      );
    ilog("The ${objects_name} have been created...", ("objects_name", objects_name ) );
    return data_processor::data_processing_status();
  }, nullptr, theApp );

  processor->trigger(data_processor::data_chunk_ptr(), 0);
  return processor;
}

std::unique_ptr<queries_commit_data_processor>
indexes_controler::start_commit_sql( bool mode, const std::string& sql_function_call, std::string objects_name ) {
  ilog("${mode} ${objects_name}...", ("objects_name", objects_name )("mode", ( mode ? "Creating" : "Dropping" ) ) );

  std::string query = std::string("SELECT ") + sql_function_call + ";";
  std::string description = "Query processor: `" + query + "'";
  std::string short_description = "index_ctrl";
  auto processor=std::make_unique< queries_commit_data_processor >(db_url_with_hived_app(_db_url), description, std::move(short_description), 
                                                                   [query, objects_name=std::move(objects_name), mode, description](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status
  {
    ilog("Attempting to execute query: `${query}`...", ("query", query ) );
    const auto start_time = fc::time_point::now();
    tx.exec( query );
    ilog(
      "${d} ${mode} of ${mod_type} done in ${time} ms",
      ("d", description)("mode", (mode ? "Creating" : "Saving and dropping")) ("mod_type", objects_name) ("time", (fc::time_point::now() - start_time).count() / 1000.0 )
      );
    ilog("The ${objects_name} have been ${mode}...", ("objects_name", objects_name )("mode", ( mode ? "created" : "dropped" ) ) );
    return data_processor::data_processing_status();
    } , nullptr, theApp);

  processor->trigger(data_processor::data_chunk_ptr(), 0);
  return processor;
}

void indexes_controler::poll_and_create_indexes() 
{
  const std::string thread_name = "haf_monitor";
  fc::set_thread_name(thread_name.c_str());
  fc::thread::current().set_name(thread_name);

  const std::string db_url = db_url_with_hived_app_as_haf_maintainer(_db_url);
  const fc::microseconds retry_budget = fc::seconds(_monitor_retry_budget_seconds);
  index_build_threads builds;
  index_build_deferral_log deferral_log;
  account_operations_recluster recluster(db_url, _recluster_settings);
  std::unique_ptr<pqxx::connection> conn;
  bool interrupted_builds_reset = false;
  std::optional<fc::time_point> failing_since;
  fc::microseconds reconnect_delay = MIN_RECONNECT_DELAY;

  while (!theApp.is_interrupt_request())
  {
    bool connection_lost = false;
    try
    {
      if (!conn)
        conn = std::make_unique<pqxx::connection>(db_url);
      {
        pqxx::nontransaction tx(*conn);
        if (!interrupted_builds_reset)
        {
          reset_interrupted_index_builds(*conn, tx);
          interrupted_builds_reset = true;
        }
        reset_indexes_of_lost_builds(*conn, tx, builds);
        process_vacuum_requests(*conn, tx);
        start_missing_index_builds(*conn, tx, builds, db_url, _build_deferral, deferral_log);
        recluster_account_operations_partitions(*conn, tx, recluster);
      }

      if (failing_since)
      {
        ilog("Index monitor reconnected to the database after ${s} seconds; polling resumed.", ("s", (fc::time_point::now() - *failing_since).to_seconds()));
        failing_since.reset();
        reconnect_delay = MIN_RECONNECT_DELAY;
      }
    }
    catch (const pqxx::broken_connection& e)
    {
      conn.reset();
      const fc::time_point now = fc::time_point::now();
      if (!failing_since)
        failing_since = now;
      const fc::microseconds failing_for = now - *failing_since;
      // A server starting up or in crash recovery is waited for as long as hived's writers wait for it.
      const fc::microseconds recovery_wait = fc::seconds(transaction_controllers::recovery_wait().count());
      const bool recovering = recovery_wait.count() > 0 && transaction_controllers::is_database_recovering(e.what());
      const fc::microseconds budget = recovering ? std::max(retry_budget, recovery_wait) : retry_budget;
      const char* budget_option = recovering && recovery_wait > retry_budget ? "psql-recovery-wait" : "psql-index-monitor-retry-budget";
      if (failing_for >= budget)
        throw std::runtime_error(
          "Index monitor could not use its database connection for " + std::to_string(failing_for.to_seconds()) +
          " seconds, exhausting its retry budget of " + std::to_string(budget.to_seconds()) +
          " seconds (" + budget_option + "); last error: " + e.what());

      if (recovering)
        wlog("Index monitor is waiting for PostgreSQL to finish starting up or recovering: ${e}. Reconnecting in ${d} seconds (failing for ${f} of ${b} seconds allowed by ${o}).",
          ("e", e.what())("d", reconnect_delay.to_seconds())("f", failing_for.to_seconds())("b", budget.to_seconds())("o", budget_option));
      else
        wlog("Index monitor has no usable database connection: ${e}. Reconnecting in ${d} seconds (failing for ${f} of ${b} seconds allowed).",
          ("e", e.what())("d", reconnect_delay.to_seconds())("f", failing_for.to_seconds())("b", budget.to_seconds()));
      connection_lost = true;
    }

    // fc refuses to yield the fiber while an exception is being handled, so never sleep inside a catch.
    if (connection_lost)
    {
      sleep_unless_interrupted(theApp, reconnect_delay);
      reconnect_delay = std::min(reconnect_delay + reconnect_delay, MAX_RECONNECT_DELAY);
    }
    else
      sleep_unless_interrupted(theApp, POLL_INTERVAL);

    builds.join_finished();
  }
  ilog("Interrupt request received, stopping polling for tables with missing indexes.");
} //end poll_and_create_indexes

}}} // namespace hive{ plugins { sql_serializer
