#include <iostream>
#include <cstdint>
#include <hive/plugins/sql_serializer/sql_serializer_plugin.hpp>
#include <hive/plugins/sql_serializer/exit_codes.hpp>

#include <hive/plugins/sql_serializer/cached_data.h>
#include <hive/plugins/sql_serializer/indexation_state.hpp>
#include <hive/plugins/sql_serializer/queries_commit_data_processor.h>
#include <hive/plugins/sql_serializer/accounts_collector.h>
#include <hive/plugins/sql_serializer/all_accounts_dumper.h>
#include <hive/plugins/sql_serializer/write_ahead_log.hpp>

#include <hive/plugins/sql_serializer/data_processor.hpp>

#include <hive/plugins/sql_serializer/sql_serializer_objects.hpp>
#include <hive/plugins/sql_serializer/vacuum_cleaner.h>
#include <hive/plugins/sql_serializer/contexts_compactor.hpp>
#include <hive/plugins/sql_serializer/operation_stage.hpp>

#include <hive/chain/util/impacted.hpp>
#include <hive/chain/util/supplement_operations.hpp>
#include <hive/chain/util/type_registrar_definition.hpp>

#include <hive/chain/database_exceptions.hpp>
#include <hive/chain/notifications.hpp>
#include <hive/chain/detail/state/reward_fund_object.hpp>
#include <hive/chain/detail/state/witness_objects.hpp>
#include <hive/chain/index.hpp>

#include <chainbase/chainbase.inl>

#include <hive/protocol/config.hpp>
#include <hive/protocol/operations.hpp>
#include <hive/protocol/hive_operations.hpp>

#include <hive/utilities/failure_exit.hpp>
#include <hive/utilities/signal.hpp>

#include <hive/plugins/sql_serializer/blockchain_data_filter.hpp>

#include <fc/git_revision.hpp>
#include <fc/io/json.hpp>
#include <fc/io/sstream.hpp>
#include <fc/crypto/hex.hpp>
#include <fc/utf8.hpp>

#include <boost/filesystem.hpp>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <map>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

namespace hive
{
using chain::block_notification;
using chain::operation_notification;
using chain::reindex_notification;

namespace plugins
{
namespace sql_serializer
{
namespace bfs = boost::filesystem;

static_assert( SYNC_FAILED_EXIT_CODE != RESUME_REFUSED_EXIT_CODE );
static_assert( SYNC_FAILED_EXIT_CODE != hive::plugins::chain::STARTUP_REFUSED_EXIT_CODE && RESUME_REFUSED_EXIT_CODE != hive::plugins::chain::STARTUP_REFUSED_EXIT_CODE );
static_assert( SYNC_FAILED_EXIT_CODE != hive::chain::IRREVERSIBLE_STATE_MIGRATION_FAILED_EXIT_CODE
  && RESUME_REFUSED_EXIT_CODE != hive::chain::IRREVERSIBLE_STATE_MIGRATION_FAILED_EXIT_CODE );

bool is_database_correct( const std::string& database_url, bool force_open_inconsistant, appbase::application& app )
{
  ilog( "Checking correctness of database..." );

  bool is_extension_created = false;
  bool is_irreversible_dirty = false;
  queries_commit_data_processor db_checker(
    database_url
    , "Check correctness"
    , "correctnes"
    , [&is_extension_created](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
      pqxx::result data = tx.exec("select 1 as _result from pg_extension where extname='hive_fork_manager';");
      is_extension_created = !data.empty();
      return data_processor::data_processing_status();
      }
      , nullptr
      , app
      );

  db_checker.trigger(data_processor::data_chunk_ptr(), 0);
  db_checker.join();

  if ( !is_extension_created ) {
    elog( "The extension 'hive_fork_manager' is not created." );
    return false;
  }

  queries_commit_data_processor db_consistency_checker(
    database_url
    , "Check consistency of irreversible data"
    , "consist"
    , [&is_irreversible_dirty](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
      
      // these tables need to be empty in haf extension script because of pg_dump/pg/restore
      tx.exec("SELECT hive.initialize_extension_data();");

      pqxx::result data = tx.exec("select hive.is_irreversible_dirty() as _result;");
      FC_ASSERT( !data.empty(), "No response from database" );
      FC_ASSERT( data.size() == 1, "Wrong data size" );
      const auto& record = data[0];
      is_irreversible_dirty = record[ "_result" ].as<bool>();
      return data_processor::data_processing_status();
      }
      , nullptr
      , app
      );

  db_consistency_checker.trigger(data_processor::data_chunk_ptr(), 0);
  db_consistency_checker.join();

  if ( !is_irreversible_dirty ) {
    return true;
  }

  wlog( "The irreversible data are in inconsistent state" );

  if ( !force_open_inconsistant ) {
    elog( "Cannot open database because irreversible data are inconsistent. Removing inconsistancy may last long time, please use 'psql-force-open-inconsistent' switch to force open." );
    return false;
  }

  wlog( "Switch 'psql-force-open-inconsistent' was used, inconsistent database will be rapaired what may last long time" );
  return true;
}

inline std::string get_operation_name(const hive::protocol::operation& op)
{
  PSQL::name_gathering_visitor v;
  return op.visit(v);
}

using num_t = std::atomic<uint64_t>;
using duration_t = fc::microseconds;
using stat_time_t = std::atomic<duration_t>;

struct stat_t
{
  stat_time_t processing_time{ duration_t{0} };
  num_t count{0};
};

struct ext_stat_t : public stat_t
{
  stat_time_t flush_time{ duration_t{0} };

  void reset()
  {
    processing_time.store( duration_t{0} );
    flush_time.store( duration_t{0} );
    count.store(0);
  }
};

struct stats_group
{
  stat_time_t sending_cache_time{ duration_t{0} };
  uint64_t workers_count{0};
  uint64_t all_created_workers{0};

  ext_stat_t blocks{};
  ext_stat_t transactions{};
  ext_stat_t operations{};

  void reset()
  {
    blocks.reset();
    transactions.reset();
    operations.reset();

    sending_cache_time.store(duration_t{0});
    workers_count = 0;
    all_created_workers = 0;
  }
};

inline std::ostream& operator<<(std::ostream& os, const stat_t& obj)
{
  return os << obj.processing_time.load().count() << " us | count: " << obj.count.load();
}

inline std::ostream& operator<<(std::ostream& os, const ext_stat_t& obj)
{
  return os << "flush time: " << obj.flush_time.load().count() << " us | processing time: " << obj.processing_time.load().count() << " us | count: " << obj.count.load();
}

inline std::ostream& operator<<(std::ostream& os, const stats_group& obj)
{
  #define __shortcut( name ) << #name ": " << obj.name << std::endl
  return os
    << "threads created since last info: " << obj.all_created_workers << std::endl
    << "currently working threads: " << obj.workers_count << std::endl
    __shortcut(blocks)
    __shortcut(transactions)
    __shortcut(operations)
    ;
}

using namespace hive::plugins::sql_serializer::PSQL;
using hive::plugins::sql_serializer::all_accounts_dumper;

constexpr size_t default_reservation_size{ 16'000u };

class custom_json_type_cache
{
public:
  void load_from_db( const std::string& db_url, appbase::application& app )
  {
    queries_commit_data_processor loader(
      db_url, "Load custom_json_types", "cjload",
      [this](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
        pqxx::result data = tx.exec("SELECT id, custom_json_id FROM hafd.custom_json_types");
        for( const auto& row : data )
        {
          int16_t id = row["id"].as<int16_t>();
          std::string cj_id = row["custom_json_id"].as<std::string>();
          _mapping[cj_id] = id;
          if( id >= _next_id )
            _next_id = id + 1;
        }
        ilog("Loaded ${n} custom_json_type mappings from database", ("n", _mapping.size()));
        return data_processor::data_processing_status();
      },
      nullptr, app
    );
    loader.trigger(data_processor::data_chunk_ptr(), 0);
    loader.join();
  }

  fc::optional<int16_t> get_type_id( const std::string& custom_json_id )
  {
    if( custom_json_id.empty() )
      return fc::optional<int16_t>();

    auto it = _mapping.find( custom_json_id );
    if( it != _mapping.end() )
      return it->second;

    // assign next id and queue for insertion
    int16_t new_id = _next_id++;
    _mapping[custom_json_id] = new_id;
    _pending_inserts.emplace_back( new_id, custom_json_id );
    return new_id;
  }

  void flush_pending( const std::string& db_url, appbase::application& app )
  {
    if( _pending_inserts.empty() )
      return;

    auto pending = std::move( _pending_inserts );
    _pending_inserts.clear();

    queries_commit_data_processor flusher(
      db_url, "Flush custom_json_types", "cjflush",
      [&pending](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
        for( const auto& [id, cj_id] : pending )
        {
          // custom_json ids are protocol-validated (max 32 chars, no special chars)
          // but escape single quotes defensively
          std::string escaped_id;
          escaped_id.reserve(cj_id.size() + 2);
          for( char c : cj_id )
          {
            if( c == '\'' ) escaped_id += "''";
            else escaped_id += c;
          }
          tx.exec("INSERT INTO hafd.custom_json_types(id, custom_json_id) OVERRIDING SYSTEM VALUE VALUES("
            + std::to_string(id) + ", '" + escaped_id + "') ON CONFLICT DO NOTHING");
        }
        return data_processor::data_processing_status();
      },
      nullptr, app
    );
    flusher.trigger(data_processor::data_chunk_ptr(), 0);
    flusher.join();
  }

private:
  std::unordered_map<std::string, int16_t> _mapping;
  std::vector<std::pair<int16_t, std::string>> _pending_inserts;
  int16_t _next_id = 1;
};

namespace detail
{

using data_processing_status = data_processor::data_processing_status;
using data_chunk_ptr = data_processor::data_chunk_ptr;

class sql_serializer_plugin_impl final
{
public:

  sql_serializer_plugin_impl(
      const std::string &url
    , hive::chain::database& _chain_db
    , const sql_serializer_plugin& _main_plugin
    , appbase::application& app
    , uint32_t _psql_operations_threads_number
    , uint32_t _psql_transactions_threads_number
    , uint32_t _psql_account_operations_threads_number
    , uint32_t _psql_index_threshold
    , uint32_t _psql_livesync_threshold
    , uint32_t _psql_first_block
    , uint32_t _pruning_tail_size
    , bool     _psql_enable_filter
    , uint32_t _psql_wal_queue_depth
    , bool     _psql_lite_mode
    , bool     _psql_lite_schema
    , uint32_t _psql_index_monitor_retry_budget
    , massive_index_policy _psql_massive_index_policy
    , index_build_deferral _index_build_deferral
    , account_operations_recluster_settings _recluster_settings
    , contexts_compactor::settings _contexts_compaction_settings
    , massive_sync_vacuum::settings _massive_sync_vacuum
    , massive_sync_pacing::settings _massive_sync_pacing
    , operation_stage::settings _operation_stage_settings
  )
  :   db_url{url},
      chain_db{_chain_db},
      main_plugin{_main_plugin},
      theApp( app ),
      psql_transactions_threads_number( _psql_transactions_threads_number ),
      psql_operations_threads_number( _psql_operations_threads_number ),
      psql_account_operations_threads_number( _psql_account_operations_threads_number ),
      psql_first_block( _psql_first_block ),
      psql_pruning_tail_size( _pruning_tail_size ),
      _lite_mode( _psql_lite_mode ),
      _lite_schema( _psql_lite_schema ),
      filter( _psql_enable_filter, op_extractor ),
      _indexation_state( _main_plugin, _chain_db, url, app,
                         _psql_transactions_threads_number,
                         _psql_operations_threads_number,
                         _psql_account_operations_threads_number,
                         _psql_index_threshold,
                         _psql_livesync_threshold,
                         _psql_first_block,
                         _pruning_tail_size,
                         write_ahead_log,
                         _psql_wal_queue_depth,
                         _psql_lite_mode,
                         _psql_index_monitor_retry_budget,
                         _psql_massive_index_policy,
                         _index_build_deferral,
                         _recluster_settings,
                         _massive_sync_vacuum,
                         _massive_sync_pacing),
      _vacuum_cleaner( db_url ),
      _contexts_compactor( db_url, _contexts_compaction_settings )
  {
    HIVE_ADD_PLUGIN_INDEX(chain_db, account_ops_seq_index);
    _is_database_initialized = is_database_initialized();
    load_initial_db_data();
    if ( _operation_stage_settings.enabled )
      _operation_stage = std::make_unique< operation_stage >( db_url, _operation_stage_settings );
  }

  ~sql_serializer_plugin_impl()
  {
    ilog(
    "Flushing: blocks: ${b} trx: ${t} operations: ${o} accounts: ${a} account_operations: ${ao} applied hardforks: ${ah} total size: ${ts}...",
    ("b", currently_caching_data->blocks.size() )
    ("t", currently_caching_data->transactions.size() )
    ("o", currently_caching_data->operations.size() )
    ("a", currently_caching_data->accounts.size() )
    ("ao", currently_caching_data->account_operations.size() )
    ("ah", currently_caching_data->applied_hardforks.size())
    ("ts", currently_caching_data->total_size )
    );
    _indexation_state.flush_all_cached_data( *currently_caching_data, _last_block_num );

    ilog("Serializer plugin is closing");
  }

  void connect_signals();
  void disconnect_signals();

  void on_pre_reindex(const reindex_notification& note);
  void on_post_reindex(const reindex_notification& note);
  void on_end_of_syncing();

  void on_pre_apply_operation(const operation_notification& note);
  void on_pre_apply_block(const block_notification& note);
  void on_post_apply_block(const block_notification& note);

  void unblock_operation_handlers(const block_notification& note);
  void block_operation_handlers(const block_notification& note);

  void handle_transactions(const vector<std::shared_ptr<hive::chain::full_transaction_type>>& transactions, const int64_t block_num);
  void replay_wal_if_necessary();
  void inform_hfm_about_starting();
  void refuse_mid_chain_start_into_empty_database();
  bool is_any_block_dumped();
  bool need_initialize_database( uint32_t block_num );
  void initialize_db();
  void collect_account_operations(int64_t operation_id, const hive::protocol::operation& op, uint32_t block_num);
  bool is_database_initialized();

  hive::chain::database::signal_connection_ptr _on_pre_apply_operation_con;
  std::unique_ptr< boost::signals2::shared_connection_block > _pre_apply_operation_blocker;
  hive::chain::database::signal_connection_ptr __on_pre_apply_block_con_initialization;
  hive::chain::database::signal_connection_ptr _on_pre_apply_block_con_unblock_operations;
  hive::chain::database::signal_connection_ptr _on_post_apply_block_con_block_operations;
  hive::chain::database::signal_connection_ptr _on_starting_reindex;
  hive::chain::database::signal_connection_ptr _on_finished_reindex;
  hive::chain::database::signal_connection_ptr _on_end_of_syncing_con;
  hive::chain::database::signal_connection_ptr _on_switch_fork_conn;
  hive::chain::database::signal_connection_ptr _on_block_failed;

  std::string db_url;
  hive::chain::database& chain_db;
  const sql_serializer_plugin& main_plugin;
  appbase::application& theApp;

  uint32_t _last_block_num = 0;
  std::atomic<uint32_t> _consecutive_block_failures{0};

  uint32_t psql_block_number = 0;
  uint32_t psql_index_threshold = 0;
  uint32_t psql_transactions_threads_number = 2;
  uint32_t psql_operations_threads_number = 5;
  uint32_t psql_account_operations_threads_number = 2;
  uint32_t psql_first_block = 1u;
  uint32_t psql_pruning_tail_size = -1;
  bool     psql_dump_account_operations = true;
  bool     _lite_mode = false;
  bool     _lite_schema = false;

  bool replay_blocklog = false;
  // hived's exit-before-sync: a replay is not continued as a P2P sync
  bool exit_before_sync = false;

  uint32_t op_in_block_number = 0;

  cached_containter_t currently_caching_data;
  std::unique_ptr<accounts_collector> collector;
  stats_group current_stats;
  type_extractor::operation_extractor op_extractor;
  blockchain_filter filter;
  write_ahead_log_manager write_ahead_log;

  indexation_state _indexation_state;
  bool _is_database_initialized;
  bool _is_hfm_informed_about_starting = false;
  vacuum_cleaner _vacuum_cleaner;
  contexts_compactor _contexts_compactor;
  /// null when psql-operation-stage is off; runs in massive sync and live alike, as long as a context consumes it
  std::unique_ptr< operation_stage > _operation_stage;
  custom_json_type_cache _custom_json_cache;

  void log_statistics()
  {
    std::cout << current_stats;
    current_stats.reset();
  }

  auto get_switch_indexes_function( const std::string& query, bool mode, const std::string& objects_name ) {
    auto function = [query, &objects_name, mode](const data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processing_status
      {
        ilog("Attempting to execute query: `${query}`...", ("query", query ) );
        const auto start_time = fc::time_point::now();
        tx.exec( query );
        ilog(
          "${mode} of ${mod_type} done in ${time} ms",
          ("mode", (mode ? "Creating" : "Saving and dropping")) ("mod_type", objects_name) ("time", (fc::time_point::now() - start_time).count() / 1000.0 )
          );
        return data_processing_status();
      };

      return function;
  }

  void init_database()
  {
    if ( psql_first_block > 1 ) {
      /* There is no much sense to disable and then enable indexes on hafd.accounts
      * After syncing  80M of blocks dumping all accounts ( c.a. 2.5M  ) lasted 100s
      */
      const auto number_of_threads =
        psql_operations_threads_number + psql_transactions_threads_number + psql_account_operations_threads_number;
      hive::plugins::sql_serializer::all_accounts_dumper(
        number_of_threads
        , db_url
        , chain_db
        , theApp
      );
    }

    auto get_type_definitions = [ this ](const data_processor::data_chunk_ptr& dataPtr, transaction_controllers::transaction& tx){
      auto types = PSQL::get_all_type_definitions( op_extractor );
      if ( types.empty() )
        return data_processing_status();;

      tx.exec( types );
      return data_processing_status();
    };
    queries_commit_data_processor processor( db_url, "Get type definitions", "typedef", get_type_definitions, nullptr, theApp );
    processor.trigger( nullptr, 0 );
    processor.join();

    _is_database_initialized = true;
  }

  void load_initial_db_data()
  {
    ilog("Loading operation's last id ...");

    psql_block_number = 0;

    queries_commit_data_processor block_loader(db_url, "Block loader", "blockload",
                                                [this](const data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processing_status
      {
        pqxx::result data = tx.exec("SELECT hb.num AS _max_block FROM hafd.blocks hb ORDER BY hb.num DESC LIMIT 1;");
        if( !data.empty() )
        {
          FC_ASSERT( data.size() == 1, "Data size" );
          const auto& record = data[0];
          psql_block_number = record["_max_block"].as<uint64_t>();
          _last_block_num = psql_block_number;
        }
        return data_processing_status();
      }
      , nullptr
      , theApp
    );

    block_loader.trigger(data_processor::data_chunk_ptr(), 0);

    block_loader.join();

    ilog("psql block number: ${pbn}.", ("pbn", psql_block_number));

    _custom_json_cache.load_from_db( db_url, theApp );
  }

  bool can_collect_blocks();
};

void sql_serializer_plugin_impl::replay_wal_if_necessary() {
  // WAL needs to be replayed always to directly move with path which previously hived has walked
  // all blocks, forks and irreversible events needs to be aligned to hived, otherwise there may be situation
  // when micro forks which happens in previously closed hived do not rewind applications data correctly

  elog("sql_serializer_plugin_impl::replay_wal_if_necessary");
  std::optional<int32_t> last_wal_sequence_number_in_db;
  auto get_wal_sequence = [&](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx){
    const pqxx::result sql_result = tx.exec("SELECT hive.get_wal_sequence_number();");
    const pqxx::field value = sql_result[0][0];
    if (!value.is_null())
      last_wal_sequence_number_in_db = value.as<int32_t>();
    return data_processing_status();
  };
  queries_commit_data_processor processor(db_url, "Get the last transaction sequence number", "trx_seq", get_wal_sequence, nullptr, theApp);
  processor.trigger(nullptr, 0);
  processor.join();

  elog("Current transaction sequence number according to the database is ${last_wal_sequence_number_in_db}", (last_wal_sequence_number_in_db));
  std::optional<write_ahead_log_manager::sequence_number_t> sequence_number_according_to_log = write_ahead_log.get_last_sequence_number();
  elog("Last transaction sequence number in the write-ahead log is ${sequence_number_according_to_log}", (sequence_number_according_to_log));

  if (last_wal_sequence_number_in_db && sequence_number_according_to_log)
  {
    if (write_ahead_log_manager::is_less_than(*last_wal_sequence_number_in_db, *sequence_number_according_to_log))
    {
      elog("Replaying transactions from the write-ahead log");

      write_ahead_log.replay_transactions_after(*last_wal_sequence_number_in_db, [&](write_ahead_log_manager::sequence_number_t sequence_number, std::string_view query) {
        elog("  Replaying transaction ${sequence_number}", (sequence_number));

        auto replay_transaction = [&](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx){
          tx.exec(std::string(query));
          tx.exec("SELECT hive.update_wal_sequence_number(" + std::to_string(sequence_number) + ")");
          return data_processing_status();
        };
        queries_commit_data_processor replay_processor(db_url, "Replay transaction", "replaytrx", replay_transaction, nullptr, theApp);
        replay_processor.trigger(nullptr, 0);
        replay_processor.join();
      });
      elog("Done replaying transactions from the write-ahead log");
    }
  }
}

void sql_serializer_plugin_impl::inform_hfm_about_starting() {
  using namespace std::string_literals;
  ilog( "Inform Hive Fork Manager about starting..." );

  // inform the db about starting hived
  auto connect_to_the_db = [&](const data_processor::data_chunk_ptr& dataPtr, transaction_controllers::transaction& tx ){
    const auto CONNECT_QUERY = "SELECT hive.connect('"s
                               + fc::git_revision_sha
                               + "',"s + std::to_string( chain_db.head_block_num() ) + "::INTEGER"
                               + ","s + std::to_string( psql_first_block ) + "::INTEGER"s
                               + ","s + std::to_string( psql_pruning_tail_size ) + "::INTEGER"s
                               + ","s + (_lite_mode ? "TRUE" : "FALSE") + "::BOOLEAN"s
                               + ","s + (_lite_schema ? "TRUE" : "FALSE") + "::BOOLEAN)"s;
    tx.exec( CONNECT_QUERY );
    return data_processing_status();
  };
  queries_commit_data_processor processor( db_url, "Connect to the db", "connectdb", connect_to_the_db, nullptr, theApp );
  processor.trigger( nullptr, 0 );
  processor.join();
}

void sql_serializer_plugin_impl::refuse_mid_chain_start_into_empty_database() {
  // init_database runs all_accounts_dumper only for psql-first-block > 1; without it, dumping from a
  // later block into an empty database leaves every account created at or below the state head missing
  const uint32_t state_head = chain_db.head_block_num();
  if ( state_head == 0 || psql_first_block > 1 || is_any_block_dumped() )
    return;

  FC_THROW_EXCEPTION( fc::assert_exception,
    "The HAF database holds no block, but the hived chain state is at head block ${n}: dumping from block ${next} would leave blocks and accounts at or below ${n} missing. "
    "Either replay from block 0 (--force-replay, or remove the chain state), or start HAF mid-chain on purpose with --psql-first-block=${next}, which dumps every account.",
    ("n", state_head)("next", state_head + 1) );
}

bool sql_serializer_plugin_impl::is_any_block_dumped() {
  bool any_block = false;
  queries_commit_data_processor block_checker( db_url, "Check if the database holds a block", "anyblock",
    [&any_block](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
      any_block = !tx.exec( "SELECT 1 FROM hafd.blocks LIMIT 1" ).empty();
      return data_processor::data_processing_status();
    }
    , nullptr
    , theApp
  );
  block_checker.trigger( nullptr, 0 );
  block_checker.join();
  return any_block;
}

void sql_serializer_plugin_impl::connect_signals()
{
  // data collection
  _on_pre_apply_operation_con = chain_db.add_pre_apply_operation_handler([&](const operation_notification& note) { on_pre_apply_operation(note); }, main_plugin);
  _pre_apply_operation_blocker = std::make_unique< boost::signals2::shared_connection_block >( *_on_pre_apply_operation_con );

  __on_pre_apply_block_con_initialization = chain_db.add_pre_apply_block_handler([&](const block_notification& note) { on_pre_apply_block(note); }, main_plugin);
  _on_finished_reindex = chain_db.add_post_reindex_handler([&](const reindex_notification& note) { on_post_reindex(note); }, main_plugin);
  _on_starting_reindex = chain_db.add_pre_reindex_handler([&](const reindex_notification& note) { on_pre_reindex(note); }, main_plugin);
  _on_end_of_syncing_con = chain_db.add_end_of_syncing_handler([&]() { on_end_of_syncing(); }, main_plugin);
  _on_switch_fork_conn = chain_db.add_switch_fork_handler(
    [&]( uint32_t block_num ){ _indexation_state.on_switch_fork( *currently_caching_data, block_num ); }, main_plugin );

  _on_pre_apply_block_con_unblock_operations = chain_db.add_pre_apply_block_handler([&](const block_notification& note) { unblock_operation_handlers(note); }, main_plugin);

  // in case when on_post_apply_block throws, then we block notifications with handling fail_apply_block
  // generated because of the exception
  _on_post_apply_block_con_block_operations = chain_db.add_post_apply_block_handler(
          [&](const block_notification& note) { on_post_apply_block(note);block_operation_handlers(note); }
          , main_plugin);

  _on_block_failed = chain_db.add_fail_apply_block_handler(
    [&](const block_notification& note) {
      uint32_t failures = ++_consecutive_block_failures;
      if( failures == 1 || failures == 10 || failures % 1000 == 0 )
      {
        elog( "sql_serializer: block ${b} failed during apply (${n} consecutive failure(s)). "
              "Reverting cached data: blocks=${blk}, ops=${ops}, txs=${txs}.",
              ("b", note.block_num)
              ("n", failures)
              ("blk", currently_caching_data->blocks.size() - currently_caching_data->stash.blocks)
              ("ops", currently_caching_data->operations.size() - currently_caching_data->stash.operations)
              ("txs", currently_caching_data->transactions.size() - currently_caching_data->stash.transactions) );
      }
      block_operation_handlers(note);
      currently_caching_data->revert_to_snapshot();
    }, main_plugin );
}

void sql_serializer_plugin_impl::disconnect_signals()
{
  hive::utilities::disconnect_signal(__on_pre_apply_block_con_initialization);
  hive::utilities::disconnect_signal(_on_pre_apply_operation_con);
  hive::utilities::disconnect_signal(_on_starting_reindex);
  hive::utilities::disconnect_signal(_on_finished_reindex);
  hive::utilities::disconnect_signal(_on_end_of_syncing_con);
  hive::utilities::disconnect_signal(_on_switch_fork_conn);
  hive::utilities::disconnect_signal(_on_pre_apply_block_con_unblock_operations);
  hive::utilities::disconnect_signal(_on_post_apply_block_con_block_operations);
  hive::utilities::disconnect_signal(_on_block_failed);
}

void sql_serializer_plugin_impl::on_pre_apply_block(const block_notification& note)
{
  // Not std::call_once: an exception unwinding through its pthread_once frame aborts hived.
  if ( !_is_hfm_informed_about_starting )
  {
    // plugin_exception is the only one HIVE_TRY_NOTIFY rethrows, so the chain stops instead of applying blocks HAF refused
    try
    {
      replay_wal_if_necessary();
      refuse_mid_chain_start_into_empty_database();
      inform_hfm_about_starting();
    }
    catch( const fc::exception& e )
    {
      FC_THROW_EXCEPTION( hive::chain::plugin_exception, "HAF failed to start: ${e}", ("e", e.to_string()) );
    }
    catch( const std::exception& e )
    {
      FC_THROW_EXCEPTION( hive::chain::plugin_exception, "HAF failed to start: ${e}", ("e", e.what()) );
    }
    _is_hfm_informed_about_starting = true;
  }

  _indexation_state.on_block( note.block_num );
  if (need_initialize_database(note.block_num) ) {
    initialize_db();
  }

  if ( can_collect_blocks() ) {
    hive::utilities::disconnect_signal(__on_pre_apply_block_con_initialization);
  }
}

bool sql_serializer_plugin_impl::need_initialize_database( uint32_t block_num ) {
  /* The database must be initialized when it is not initialized already
   * and
   *  one block before the first synced block psql_first_block
   * or
   *  is state which allow to collect blocks
   */
  // database is already initialized
  if ( _is_database_initialized ) {
    return false;
  }

  // we have to initialize database one block before the first synced block
  if ( block_num == ( psql_first_block - 1 ) ) {
    return true;
  }

  // unfortunately genesis block (block_num == 0) will not arrive,
  // so we need additional check for syncing from the first block
  if ( psql_first_block == 1 && block_num == 1 ) {
    return true;
  }

  return can_collect_blocks();
}

// returns true when it is a first block to sync after start/re-start
void sql_serializer_plugin_impl::initialize_db()
{
  ilog("Initializing database...");

  /// Let's init our database before applying first block (resync case)...:
  init_database();

  ilog("Leaving a initializing database");

  return;
}


struct hardfork_id_extractor_visitor
{
  typedef void result_type;

  int hardfork_id;
  template<typename T>
  void operator()( const T& op )
    {
      hardfork_id = -1;
    }

  void operator()( const hive::protocol::hardfork_operation& op )
    {
      hardfork_id = op.hardfork_id;
    }
};

int get_hardfork_id(const hive::protocol::operation& op)
{
  hardfork_id_extractor_visitor vis;
  op.visit(vis);
  return vis.hardfork_id;
}

void sql_serializer_plugin_impl::on_pre_apply_operation(const operation_notification& note)
{
  // we need to work in the preapply stage because only here we can collect virtual operations
  FC_ASSERT((chain_db.is_processing_block() && chain_db.is_producing_block()==false), "SQL serializer shall process only operations contained by finished blocks");

  if(!is_effective_operation(note.op))
    return;

  if(!can_collect_blocks())
    return;

  if (note.op.which() == hive::protocol::operation::tag<hive::protocol::effective_comment_vote_operation>::value)
    hive::util::supplement_operation(note.op, chain_db);

  const bool is_virtual = hive::protocol::is_virtual_operation(note.op);
  FC_ASSERT( is_virtual || note.trx_in_block >= 0,  "Non is_producing real operation with trx_in_block = -1" );

  const auto operation_id = PSQL::processing_objects::get_operation_id( note.block, op_in_block_number );
  collect_account_operations( operation_id, note.op, note.block );

  if( collector->is_op_accepted() )
  {
    filter.remember_trx_id( note.trx_in_block );

    cached_containter_t& cdtf = currently_caching_data; // alias

   int hardfork_num = get_hardfork_id(note.op);
    if(hardfork_num > 0)
    {
      cdtf->applied_hardforks.emplace_back(
        hardfork_num,
        note.block,
        operation_id
      );
    }

    fc::optional<int16_t> cj_type_id;
    if( note.op.which() == hive::protocol::operation::tag<hive::protocol::custom_json_operation>::value )
    {
      const auto& cj_op = note.op.get<hive::protocol::custom_json_operation>();
      cj_type_id = _custom_json_cache.get_type_id( cj_op.id );
    }

    cdtf->operations.emplace_back(
      operation_id,
      note.block,
      note.trx_in_block,
      static_cast<int16_t>( note.op.which() ),
      note.op_in_trx,
      note.op,
      cj_type_id
    );
  }
  ++op_in_block_number;
}

void sql_serializer_plugin_impl::on_post_apply_block(const block_notification& note)
{
  try
  {
    _last_block_num = note.block_num;
    _consecutive_block_failures = 0;
    if(!can_collect_blocks())
      return;
    op_in_block_number = 0;

    handle_transactions(note.full_block->get_full_transactions(), note.block_num);

    const hive::chain::signed_block_header& block_header = note.full_block->get_block_header();
    const auto* account_ptr = chain_db.find_account(block_header.witness);
    int32_t account_id = account_ptr->get_id();
    const hive::chain::witness_object* witness_ptr = chain_db.find_witness(block_header.witness);

    const hive::chain::dynamic_global_property_object& dgpo = chain_db.get_dynamic_global_properties();

    /* dgpo no longer tracks the global reward fund (it lives in reward_fund_object from
       genesis since hive 0a4b7c445); keep the historical column semantics: fund balance
       before HF17, zero afterwards (the old dgpo field was zeroed at HF17). */
    const hive::protocol::HIVE_asset total_reward_fund_hive =
      chain_db.has_hardfork( HIVE_HARDFORK_0_17__771 ) ?
      hive::protocol::HIVE_asset() : chain_db.get_reward_fund().get_reward_balance();

    currently_caching_data->total_size += note.block_id.data_size() + sizeof(note.block_num);
    currently_caching_data->blocks.emplace_back(
      note.block_id,
      note.block_num,
      block_header.timestamp,
      note.prev_block_id,
      account_id,
      block_header.transaction_merkle_root,
      (block_header.extensions.size() == 0) ? fc::optional<std::string>() : fc::optional<std::string>(fc::json::to_string( block_header.extensions )),
      block_header.witness_signature,
      witness_ptr->signing_key,

      dgpo.get_hbd_interest_rate(),

      dgpo.get_total_vesting_shares(),
      dgpo.get_total_vesting_fund_hive(),

      total_reward_fund_hive,

      dgpo.get_virtual_supply(),
      dgpo.get_current_supply(),

      dgpo.get_current_hbd_supply(),
      dgpo.get_initial_hbd_supply()
      );

    _custom_json_cache.flush_pending( db_url, theApp );

    _indexation_state.trigger_data_flush( *currently_caching_data, _last_block_num );

    filter.clear();

    _vacuum_cleaner.vacuum( _indexation_state.is_pruning_enabled(), note.block_num );
    _contexts_compactor.on_block( _indexation_state.is_live() );

    if(note.block_num % 100'000 == 0)
    {
        log_statistics();
    }
  }
  catch (...)
  {
    hive::utilities::request_failure_exit( theApp, SYNC_FAILED_EXIT_CODE );
    throw;
  }
}

void sql_serializer_plugin_impl::unblock_operation_handlers(const block_notification& note)
{
  currently_caching_data->snapshot_current_sizes();
  _pre_apply_operation_blocker->unblock();
}

void sql_serializer_plugin_impl::block_operation_handlers(const block_notification& note)
{
  /// block operations signals
  _pre_apply_operation_blocker->block();
}

void sql_serializer_plugin_impl::handle_transactions(const vector<std::shared_ptr<hive::chain::full_transaction_type>>& transactions, const int64_t block_num)
{
  int64_t trx_in_block = 0;

  for(auto& trx : transactions)
  {
    if( !filter.is_trx_accepted( trx_in_block ) )
    {
      ++trx_in_block;
      continue;
    }

    auto hash = trx->get_transaction_id();
    const hive::protocol::signed_transaction& signed_trx = trx->get_transaction();
    size_t sig_size = signed_trx.signatures.size();
    int64_t rc_cost = trx->get_rc_cost();

    currently_caching_data->total_size += sizeof(hash) + sizeof(block_num) + sizeof(trx_in_block) +
      sizeof(signed_trx.ref_block_num) + sizeof(signed_trx.ref_block_prefix) + sizeof(signed_trx.expiration) + sizeof(signed_trx.signatures[0]) +
      sizeof(rc_cost);

    currently_caching_data->transactions.emplace_back(
      hash,
      block_num,
      trx_in_block,
      signed_trx.ref_block_num,
      signed_trx.ref_block_prefix,
      signed_trx.expiration,
      (sig_size == 0) ? fc::optional<signature_type>() : fc::optional<signature_type>(signed_trx.signatures[0]),
      (rc_cost < 0) ? fc::optional<int64_t>() : fc::optional<int64_t>(rc_cost)
    );

    if(sig_size > 1)
    {
      auto itr = signed_trx.signatures.begin() + 1;
      while(itr != signed_trx.signatures.end())
      {
        currently_caching_data->transactions_multisig.emplace_back(
          hash,
          block_num,
          *itr
        );
        ++itr;
      }
    }

    trx_in_block++;
  }
}

void sql_serializer_plugin_impl::on_pre_reindex(const reindex_notification& note)
{
  ilog("Entering a reindex init...");

  const bool replay_ends_sync = note.args.stop_replay_at != 0 || exit_before_sync;
  if ( note.args.stop_replay_at ) {
    _indexation_state.on_pre_reindex( *currently_caching_data, _last_block_num, ( note.args.stop_replay_at - _last_block_num ), note.max_block_number, replay_ends_sync );
  } else {
    _indexation_state.on_pre_reindex( *currently_caching_data, _last_block_num, 0, note.max_block_number, replay_ends_sync );
  }
  ilog("Leaving a reindex init...");
}

void sql_serializer_plugin_impl::on_post_reindex(const reindex_notification& note)
{
  ilog("finishing from post reindex");

  _indexation_state.on_post_reindex( *currently_caching_data, _last_block_num, note.args.stop_replay_at );
}

void sql_serializer_plugin_impl::on_end_of_syncing()
{
  _indexation_state.on_end_of_syncing( *currently_caching_data, _last_block_num );
  if (need_initialize_database( _last_block_num ) ) {
    initialize_db();
  }
}

bool sql_serializer_plugin_impl::can_collect_blocks() {
  return _indexation_state.collect_blocks();
}

void sql_serializer_plugin_impl::collect_account_operations(
    int64_t operation_id
  , const hive::protocol::operation& op
  , uint32_t block_num
)
{
  collector->collect(operation_id, op, block_num);
}

bool
sql_serializer_plugin_impl::is_database_initialized() {
  bool is_database_initialized = false;
  queries_commit_data_processor blocks_checker(
      db_url
    , "Check if any block is dumped"
    , "blockcheck"
    , [&is_database_initialized](const data_processor::data_chunk_ptr&, transaction_controllers::transaction& tx) -> data_processor::data_processing_status {
      pqxx::result data = tx.exec("select 1 from hafd.operation_types limit 1");
      is_database_initialized = !data.empty();
      return data_processor::data_processing_status();
    }
    , nullptr
    , theApp
  );

  blocks_checker.trigger(data_processor::data_chunk_ptr(), 0);
  blocks_checker.join();

  return is_database_initialized;
}

} // namespace detail

sql_serializer_plugin::sql_serializer_plugin() {}
sql_serializer_plugin::~sql_serializer_plugin() {}


void sql_serializer_plugin::set_program_options(appbase::options_description &cli, appbase::options_description &cfg)
{
  cfg.add_options()("psql-url", boost::program_options::value<string>(), "postgres connection string")
                    ("psql-index-threshold", appbase::bpo::value<uint32_t>()->default_value( 20'000'000 ), "indexes/constraints will be recreated if `psql_block_number + psql_index_threshold >= head_block_number`")
                    ("psql-massive-index-policy", appbase::bpo::value<std::string>()->default_value( "drop-all" ), "indexes of the irreversible tables dropped during a massive sync (replay or P2P sync above psql-index-threshold): `drop-all` drops all of them; `keep-monotonic` keeps the ones whose key grows with the chain, so applications that opted in with hive.app_context_set_early_block_processing can process blocks while hived replays, and defers the others to the end of the sync")
                    ("psql-index-build-finalizing-distance", appbase::bpo::value<uint32_t>()->default_value( index_build_deferral{}.finalizing_head_distance ), "while live, hived starts no CREATE INDEX CONCURRENTLY of an index registered with hive.register_index_dependency while a context, attached or detached, is finalizing its sync: flagged with hive.app_set_finalizing, or in a massive-sync stage at most this many blocks behind the irreversible head")
                    ("psql-index-build-max-deferral", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( index_build_deferral{}.max_deferral.count() ) ), "seconds after its registration an index build stops waiting for finalizing contexts (see psql-index-build-finalizing-distance) and starts anyway")
                    ("psql-account-operations-recluster-threads", appbase::bpo::value<uint32_t>()->default_value( account_operations_recluster_settings{}.max_concurrent ), "while live, hived re-clusters the partitions of hafd.account_operations whose rows inserted since they were last ordered passed psql-account-operations-recluster-tail-percent and psql-account-operations-recluster-min-tail-rows, by CLUSTER of each on a connection of its own, at most this many at once. A CLUSTER waits at most 1 s for its lock, and then holds back the partition's reads and hived's writes until it ends, so HAF's irreversible head falls behind for as long. 0, the default, disables it; 1 keeps that stall to one CLUSTER at a time")
                    ("psql-account-operations-recluster-tail-percent", appbase::bpo::value<uint32_t>()->default_value( account_operations_recluster_settings{}.min_tail_percent ), "a partition of hafd.account_operations is re-clustered once the rows inserted into it since it was last ordered are at least this percent of the rows it had then (see psql-account-operations-recluster-threads)")
                    ("psql-account-operations-recluster-min-tail-rows", appbase::bpo::value<uint64_t>()->default_value( account_operations_recluster_settings{}.min_tail_rows ), "and at least this many rows (see psql-account-operations-recluster-threads)")
                    ("psql-account-operations-recluster-max-lag", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( account_operations_recluster_settings{}.max_lag.count() ) ), "seconds HAF's irreversible head may be old for a re-cluster of a partition of hafd.account_operations to start (see psql-account-operations-recluster-threads), so that hived catches up first")
                    ("psql-account-operations-recluster-max-partition-mb", appbase::bpo::value<uint64_t>()->default_value( account_operations_recluster_settings{}.max_partition_bytes >> 20 ), "megabytes, indexes included, above which a partition of hafd.account_operations is not re-clustered automatically (see psql-account-operations-recluster-threads), so that a CLUSTER holds back hived's writes for about 20 s at most; split it with hive.split_account_operations_partition or CLUSTER it by hand instead. 0 lifts the cap")
                    ("psql-recovery-wait", appbase::bpo::value<uint32_t>()->default_value( 3600 ), "seconds hived's database writers and its index monitor keep reconnecting, after losing their connections, while PostgreSQL refuses connections because it is starting up or in crash recovery; when it still refuses them after that, hived shuts down. 0 gives such failures no more retries than any other connection failure")
                    ("psql-index-monitor-retry-budget", appbase::bpo::value<uint32_t>()->default_value( indexation_state::DEFAULT_INDEX_MONITOR_RETRY_BUDGET ), "seconds the live-sync index monitor keeps reconnecting after losing its database connection before hived shuts down; while PostgreSQL refuses connections because it is starting up or in crash recovery, it keeps reconnecting for psql-recovery-wait when that is longer")
                    ("psql-operations-threads-number", appbase::bpo::value<uint32_t>()->default_value( 5 ), "number of threads which dump operations to database during reindexing")
                    ("psql-transactions-threads-number", appbase::bpo::value<uint32_t>()->default_value( 2 ), "number of threads which dump transactions to database during reindexing")
                    ("psql-account-operations-threads-number", appbase::bpo::value<uint32_t>()->default_value( 2 ), "number of threads which dump account operations to database during reindexing")
                    ("psql-enable-account-operations-dump", appbase::bpo::value<bool>()->default_value( true ), "enable collect data to account_operations table")
                    ("psql-force-open-inconsistent", appbase::bpo::bool_switch()->default_value( false ), "force open database even when irreversible data are inconsistent")
                    ("psql-livesync-threshold", appbase::bpo::value<uint32_t>()->default_value( 0 ), "threshold to move synchronization state during start immediatly to live")
                    ("psql-track-account-range", boost::program_options::value< std::vector<std::string> >()->composing()->multitoken(), "Defines a range of accounts to track as a json pair [\"from\",\"to\"] [from,to]. Can be specified multiple times.")
                    ("psql-track-operations", boost::program_options::value< std::vector<std::string> >()->composing(), "Defines operations' types to track. Can be specified multiple times.")
                    ("psql-track-body-operations", boost::program_options::value< std::vector<std::string> >()->composing()->multitoken(), "For a type of operation it's defined a regex that filters body of operation and decides if it's excluded. Can be specified multiple times. A complex regex can cause slowdown or processing can be even abandoned due to complexity.")
                    ("psql-enable-filter", appbase::bpo::value<bool>()->default_value( true ), "enable filtering accounts and operations")
                    ("psql-first-block", appbase::bpo::value<uint32_t>()->default_value( 1u ), "first synced block")
                    ("psql-wal-directory", boost::program_options::value<bfs::path>(), "write-ahead log for data sent from hived to PostgreSQL")
                    ("psql-wal-queue-depth", appbase::bpo::value<uint32_t>()->default_value( 200 ), "maximum WAL commands queued before blocking (default: 200). During live sync there are ~2 commands per block, so 200 ~ 100 blocks ~ 5 minutes")
                    ("psql-prune-blocks", appbase::bpo::value<uint32_t>()->default_value( 0 ), "number of recent blocks to keep; older processed blocks are pruned. 0 disables pruning")
                    ("psql-lite-mode", appbase::bpo::bool_switch()->default_value( false ), "enable lite mode: only irreversible blocks are pushed to the database, no fork handling")
                    ("psql-lite-schema", appbase::bpo::bool_switch()->default_value( false ), "enable lite schema: permanently strip reversible tables, fork table, and forking columns from the database (implies --psql-lite-mode)")
                    ("psql-contexts-compaction-threshold", appbase::bpo::value<uint32_t>()->default_value( contexts_compactor::settings{}.threshold_pages ), "while live, hafd.contexts is rewritten with VACUUM FULL once its heap has more pages than this; 0 disables the compaction")
                    ("psql-contexts-compaction-gate-timeout", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( contexts_compactor::settings{}.gate_timeout.count() ) ), "milliseconds a compaction of hafd.contexts polls for a moment no application iterates (it never queues for the gate, so applications never wait behind it) before it is skipped until a later block; must be greater than 0")
                    ("psql-contexts-compaction-lock-timeout", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( contexts_compactor::settings{}.lock_timeout.count() ) ), "milliseconds VACUUM FULL hafd.contexts waits for its table lock before the compaction is skipped until a later block; must be greater than 0. It bounds only that wait: once the lock is granted, hived's statements on the table and new applications' iterations wait for the whole rewrite")
                    ("psql-massive-sync-vacuum", appbase::bpo::value<bool>()->default_value( true ), "during a massive sync hived itself freezes hafd.operations, hafd.transactions and hafd.blocks and vacuums hafd.account_operations, each time they grew by psql-massive-sync-vacuum-span-mb (by default a quarter of shared_buffers), while their pages are still in shared buffers, and turns their insert autovacuum off until the sync ends (and at its start, after a sync that crashed). false leaves both the vacuums and the tables' autovacuum settings to PostgreSQL")
                    ("psql-massive-sync-vacuum-span-mb", appbase::bpo::value<uint32_t>()->default_value( massive_sync_vacuum::settings{}.span_mb ), "MB the tables psql-massive-sync-vacuum vacuums grow between its passes. 0 keeps a quarter of shared_buffers. A shorter span freezes pages before applications close to the head read them, so they do not dirty them again setting hint bits, at the cost of more passes and more WAL")
                    ("psql-massive-sync-pacing", appbase::bpo::value<bool>()->default_value( massive_sync_pacing::settings{}.enabled ), "during a massive sync hived pauses dumping blocks while a context registered with hive.app_set_massive_sync_pacing, and not in its live stage (attached or detached), trails the head committed by hive.end_massive_sync by more than its maximum lead, until it is within 75% of it. false ignores the registrations")
                    ("psql-massive-sync-pacing-max-pause", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( massive_sync_pacing::settings{}.max_pause.count() ) ), "seconds a context registered for massive sync pacing may hold block dumping without a break before it is ignored, with a warning, until it is back within 75% of its maximum lead")
                    ("psql-massive-sync-pacing-stall-time", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( massive_sync_pacing::settings{}.stall_time.count() ) ), "seconds a context registered for massive sync pacing may go without moving (neither its current block nor the last call of its application to the API that moves it changes) before it is not paced, as one whose application is not running, until it moves. 0 paces such a context anyway, up to psql-massive-sync-pacing-max-pause")
                    ("psql-massive-sync-pacing-release-distance", appbase::bpo::value<uint32_t>()->default_value( massive_sync_pacing::settings{}.release_distance ), "massive sync pacing ends once HAF's head is within this many blocks of the block the massive sync ends at: the block hived stops at, or the block log's head, in a replay that ends the sync (a stop block, or exit-before-sync); otherwise the network head, estimated from the head block's time, when higher, as a replay goes on to a P2P sync. So HAF reaches it, and starts its index phase, while the paced contexts finish. 0 paces to the end")
                    ("psql-massive-sync-pacing-mode", appbase::bpo::value<std::string>()->default_value( to_string( pacing_rule::settings{}.mode ) ), "what massive sync pacing bounds a registered context's lead against: `head` the last block it may be given (HAF's committed head, or its operation stage hold); `spread` (the default) the block of the fastest paced context, when lower, so a context that falls behind the others holds HAF only once it trails the fastest by its maximum lead, while the fastest is bounded by the head; `slack` the head, but a context whose lag behind the head is no larger than psql-massive-sync-pacing-slack-window seconds before, so it keeps up with the head, may trail by psql-massive-sync-pacing-slack-factor times its maximum lead. A registered maximum lead of 100,000-300,000 blocks is recommended for applications that keep up, so they share the database cache")
                    ("psql-massive-sync-pacing-slack-window", appbase::bpo::value<uint32_t>()->default_value( static_cast<uint32_t>( pacing_rule::settings{}.slack_window.count() ) ), "in psql-massive-sync-pacing-mode slack: seconds over which a context must keep its lag behind the head from growing to be allowed its slack cap")
                    ("psql-massive-sync-pacing-slack-factor", appbase::bpo::value<uint32_t>()->default_value( pacing_rule::settings{}.slack_factor ), "in psql-massive-sync-pacing-mode slack: the slack cap of a context that keeps up with the head, in times its maximum lead (blocks and operations)")
                    ("psql-massive-sync-pacing-dense-ops-per-block", appbase::bpo::value<uint32_t>()->default_value( massive_sync_pacing::settings{}.dense_operations_per_block ), "a context's maximum lead of N blocks for massive sync pacing also allows N times this many operations (rows of hafd.operations) in the blocks it trails by: it holds block dumping only while it trails by more than both, and is within 75% of its maximum lead once within 75% of either. So the blocks bound the lead where the chain has more operations per block than this, and in its sparse early range the context may trail by more blocks. 0 bounds the lead by the blocks alone")
                    ("psql-operation-stage", appbase::bpo::value<bool>()->default_value( operation_stage::settings{}.enabled ), "hived stages, once, the operations of the 10,000-block ranges that the contexts that called hive.app_attach_staged_operations, and are not in their live stage (attached or detached), are about to read: each range into an UNLOGGED chunk loaded by COPY FREEZE, dropped once every such context passed it. While hived dumps a massive sync, those contexts are given blocks only up to the last staged chunk boundary below its head. Without such contexts it only checks for them every 2 s. false never stages, so those contexts read hafd.operations themselves")
                    ("psql-operation-stage-cap-mb", appbase::bpo::value<uint32_t>()->default_value( operation_stage::settings{}.cap_mb ), "MB the chunks of psql-operation-stage may take; a context that needs more is ignored, and reads hafd.operations itself, until it catches up. Massive sync pacing does not hold a paced context within it. 0 takes 3% of shared_buffers")
                    ;
}

void sql_serializer_plugin::plugin_initialize(const boost::program_options::variables_map &options)
{
  ilog("Initializing sql serializer plugin");
  FC_ASSERT(options.count("psql-url"), "`psql-url` is required argument");

  auto& db = get_app().get_plugin<hive::plugins::chain::chain_plugin>().db();

  FC_ASSERT(
      options["psql-first-block"].as<uint32_t>() > 0u
    , "psql-first-block option value ${v} is less than 1"
    , ("v", options["psql-first-block"].as<uint32_t>() )
  );
  FC_ASSERT(
      options["psql-massive-sync-pacing-slack-factor"].as<uint32_t>() > 0u
    , "psql-massive-sync-pacing-slack-factor option value ${v} is less than 1"
    , ("v", options["psql-massive-sync-pacing-slack-factor"].as<uint32_t>() )
  );

  transaction_controllers::set_recovery_wait( std::chrono::seconds( options["psql-recovery-wait"].as<uint32_t>() ) );

  FC_ASSERT( is_database_correct( options["psql-url"].as<fc::string>(), options["psql-force-open-inconsistent"].as<bool>(), get_app() )
              , "SQL database is in invalid state"
  );

  const operation_stage::settings stage_settings{
      options["psql-operation-stage"].as<bool>()
    , options["psql-operation-stage-cap-mb"].as<uint32_t>()
  };
  my = std::make_unique<detail::sql_serializer_plugin_impl>(
    options["psql-url"].as<fc::string>()
    , db
    , *this
    , get_app()
    , options["psql-operations-threads-number"].as<uint32_t>()
    , options["psql-transactions-threads-number"].as<uint32_t>()
    , options["psql-account-operations-threads-number"].as<uint32_t>()
    , options["psql-index-threshold"].as<uint32_t>()
    , options["psql-livesync-threshold"].as<uint32_t>()
    , options["psql-first-block"].as<uint32_t>()
    , options["psql-prune-blocks"].as<uint32_t>()
    , options["psql-enable-filter"].as<bool>()
    , options["psql-wal-queue-depth"].as<uint32_t>()
    , options["psql-lite-mode"].as<bool>() || options["psql-lite-schema"].as<bool>()
    , options["psql-lite-schema"].as<bool>()
    , options["psql-index-monitor-retry-budget"].as<uint32_t>()
    , parse_massive_index_policy( options["psql-massive-index-policy"].as<std::string>() )
    , index_build_deferral{
          options["psql-index-build-finalizing-distance"].as<uint32_t>()
        , std::chrono::seconds( options["psql-index-build-max-deferral"].as<uint32_t>() )
      }
    , account_operations_recluster_settings{
          options["psql-account-operations-recluster-threads"].as<uint32_t>()
        , options["psql-account-operations-recluster-tail-percent"].as<uint32_t>()
        , options["psql-account-operations-recluster-min-tail-rows"].as<uint64_t>()
        , std::chrono::seconds( options["psql-account-operations-recluster-max-lag"].as<uint32_t>() )
        , options["psql-account-operations-recluster-max-partition-mb"].as<uint64_t>() << 20
      }
    , contexts_compactor::settings{
          options["psql-contexts-compaction-threshold"].as<uint32_t>()
        , std::chrono::milliseconds( options["psql-contexts-compaction-gate-timeout"].as<uint32_t>() )
        , std::chrono::milliseconds( options["psql-contexts-compaction-lock-timeout"].as<uint32_t>() )
      }
    , massive_sync_vacuum::settings{
          options["psql-massive-sync-vacuum"].as<bool>()
        , options["psql-massive-sync-vacuum-span-mb"].as<uint32_t>()
      }
    , massive_sync_pacing::settings{
          options["psql-massive-sync-pacing"].as<bool>()
        , std::chrono::seconds( options["psql-massive-sync-pacing-max-pause"].as<uint32_t>() )
        , std::chrono::seconds( options["psql-massive-sync-pacing-stall-time"].as<uint32_t>() )
        , options["psql-massive-sync-pacing-dense-ops-per-block"].as<uint32_t>()
        , options["psql-massive-sync-pacing-release-distance"].as<uint32_t>()
        , pacing_rule::settings{
              parse_pacing_mode( options["psql-massive-sync-pacing-mode"].as<std::string>() )
            , std::chrono::seconds( options["psql-massive-sync-pacing-slack-window"].as<uint32_t>() )
            , options["psql-massive-sync-pacing-slack-factor"].as<uint32_t>()
          }
        , stage_settings
      }
    , stage_settings
  );

  // settings
  my->psql_index_threshold = options["psql-index-threshold"].as<uint32_t>();
  my->psql_dump_account_operations = options["psql-enable-account-operations-dump"].as<bool>();
  my->exit_before_sync = options.count( "exit-before-sync" ) && options["exit-before-sync"].as<bool>();

  my->currently_caching_data = std::make_unique<cached_data_t>( default_reservation_size );

  my->filter.fill( options, "psql-track-account-range", "psql-track-operations", "psql-track-body-operations" );

  if( my->filter.is_enabled() )
    my->collector = std::make_unique<filtered_accounts_collector>( db, *my->currently_caching_data, my->psql_dump_account_operations, my->filter );
  else
    my->collector = std::make_unique<accounts_collector>( db, *my->currently_caching_data, my->psql_dump_account_operations );

  my->replay_blocklog = options.count( "force-replay" ) ? options.at( "force-replay" ).as<bool>() : false;
  my->replay_blocklog = options.at( "replay-blockchain").as<bool>() || my->replay_blocklog;

  bfs::path wal_directory = get_app().data_dir() / "blockchain" / "haf_wal";
  if (options.count("psql-wal-directory"))
  {
    const bfs::path wal_dir_option = options.at("psql-wal-directory").as<bfs::path>();
    wal_directory = wal_dir_option.is_relative() ?  get_app().data_dir() / wal_dir_option : wal_dir_option;
  }
  my->write_ahead_log.open(wal_directory);

  // signals
  my->connect_signals();
}

void sql_serializer_plugin::plugin_startup()
{
  ilog("sql::plugin_startup()");
}

void sql_serializer_plugin::plugin_shutdown()
{
  ilog("Flushing left data...");

  my->disconnect_signals();
  my->_operation_stage.reset();

  ilog("Done. Connection closed");
}

} // namespace sql_serializer
}    // namespace plugins
} // namespace hive


HIVE_DEFINE_TYPE_REGISTRAR_REGISTER_TYPE(hive::plugins::sql_serializer::account_ops_seq_index)

// Explicit template instantiation for chainbase index methods
template const chainbase::generic_index<hive::plugins::sql_serializer::account_ops_seq_index>& chainbase::database::get_index<hive::plugins::sql_serializer::account_ops_seq_index>() const;
template chainbase::generic_index<hive::plugins::sql_serializer::account_ops_seq_index>& chainbase::database::get_mutable_index<hive::plugins::sql_serializer::account_ops_seq_index>();
