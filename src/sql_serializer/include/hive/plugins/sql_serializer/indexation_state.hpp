#pragma once

#include <cstdint>
#include <hive/plugins/sql_serializer/indexes_controler.h>
#include <hive/plugins/sql_serializer/massive_sync_pacing.hpp>
#include <hive/plugins/sql_serializer/massive_sync_vacuum.hpp>
#include <hive/plugins/sql_serializer/write_ahead_log.hpp>

#include <hive/chain/database.hpp>

#include <boost/signals2.hpp>
#include <fc/time.hpp>

#include <limits>
#include <memory>
#include <string>

namespace hive::chain{
  class database;
}

namespace hive::plugins::sql_serializer {
  class data_dumper;
  class insert_autovacuum_restorer;
  class sql_serializer_plugin;
  struct cached_data_t;

  class indexation_state
  {
    public:
      class flush_trigger;
      static constexpr auto NO_IRREVERSIBLE_BLOCK = std::numeric_limits< int32_t >::max();

      static constexpr uint32_t DEFAULT_WAL_QUEUE_DEPTH = 200;
      static constexpr uint32_t DEFAULT_INDEX_MONITOR_RETRY_BUDGET = 900;

      indexation_state(
          const sql_serializer_plugin& main_plugin
        , hive::chain::database& chain_db
        , std::string db_url
        , appbase::application& app
        , uint32_t psql_transactions_threads_number
        , uint32_t psql_operations_threads_number
        , uint32_t psql_account_operations_threads_number
        , uint32_t psql_index_threshold
        , uint32_t psql_livesync_threshold
        , uint32_t psql_first_block
        , uint32_t pruning_tail_size
        , write_ahead_log_manager& write_ahead_log
        , uint32_t wal_queue_depth = DEFAULT_WAL_QUEUE_DEPTH
        , bool lite_mode = false
        , uint32_t index_monitor_retry_budget_seconds = DEFAULT_INDEX_MONITOR_RETRY_BUDGET
        , massive_index_policy index_policy = massive_index_policy::drop_all
        , index_build_deferral build_deferral = index_build_deferral{}
        , account_operations_recluster_settings recluster_settings = account_operations_recluster_settings{}
        , massive_sync_vacuum::settings vacuum_settings = massive_sync_vacuum::settings{}
        , massive_sync_pacing::settings pacing_settings = massive_sync_pacing::settings{}
      );
      ~indexation_state() = default;
      indexation_state& operator=( indexation_state& ) = delete;
      indexation_state( indexation_state& ) = delete;
      indexation_state& operator=( indexation_state&& ) = delete;
      indexation_state( indexation_state&& ) = delete;

      /// replay_target: the last block the replay applies, the block log's head or the block hived stops at;
      /// replay_ends_sync: hived does not go on to a P2P sync after it (a stop block, or exit-before-sync)
      void on_pre_reindex( cached_data_t& cached_data, int last_block_num, uint32_t number_of_blocks_to_add, uint32_t replay_target, bool replay_ends_sync );
      void on_post_reindex( cached_data_t& cached_data, uint32_t last_block_num, uint32_t _stop_replay_at );
      void on_end_of_syncing( cached_data_t& cached_data, int last_block_num );
      void on_first_block( int last_block_num );
      void on_block( int last_block_num );

      // call when fork occurs, block_num -> first abanoned block
      void on_switch_fork( cached_data_t& cached_data, uint32_t block_num );

      // trying triggers flushing data to databes, cahed data ma by modified (shrinked) or not
      void trigger_data_flush( cached_data_t& cached_data, int last_block_num );

      // is current state allow to collect blocks
      bool collect_blocks() const;

      void wait_for_contexts();
    private:
      static constexpr uint32_t COLLECT_BLOCKS_MASK = 0xA0;
      enum class INDEXATION : uint32_t {
           START=0x00
         , WAIT=0x01
         , REINDEX_WAIT=0x02
         , REINDEX=0xA0
         , P2P=0xA1
         , LIVE=0xA2
      };
      static constexpr auto UNKNOWN = std::numeric_limits< uint32_t >::max();
      void update_state( INDEXATION state, cached_data_t& cached_data, uint32_t last_block_num, uint32_t number_of_blocks_to_add = UNKNOWN );

      void on_irreversible_block( uint32_t block_num );
      void flush_all_data_to_reversible( cached_data_t& cached_data );

    public:

      void move_irreversible_blocks( cached_data_t& cached_data );
      void flush_all_cached_data( cached_data_t& cached_data, int last_block_num );
      bool is_pruning_enabled() const { return _psql_pruning_tail_size > 0; }
      bool is_live() const { return get_state() == INDEXATION::LIVE; }

    private:
      void force_trigger_flush_with_all_data( cached_data_t& cached_data, int last_block_num );
      bool can_move_to_livesync() const;
      uint32_t expected_number_of_blocks_to_sync() const;
      /// The block the current massive sync ends at, for massive sync pacing's release.
      uint32_t massive_sync_end() const;
      /// The pacing of the current massive sync, made on its first dumper; null when psql-massive-sync-pacing is off.
      std::shared_ptr< massive_sync_pacing > massive_sync_pacing_for_dumper();

      INDEXATION get_state() const;
      void set_state( INDEXATION _new_state );
    private:
      const sql_serializer_plugin& _main_plugin;
      hive::chain::database& _chain_db;
      const std::string _db_url;
      appbase::application& theApp;

      const uint32_t _psql_transactions_threads_number;
      const uint32_t _psql_operations_threads_number;
      const uint32_t _psql_account_operations_threads_number;
      const uint32_t _psql_livesync_threshold;
      const uint32_t _psql_first_block;
      const uint32_t _psql_pruning_tail_size;
      const uint32_t _psql_wal_queue_depth;
      const bool _lite_mode;
      /// psql-massive-sync-vacuum: hived vacuums the tables a massive sync fills itself, with their insert autovacuum off;
      /// null when it is off. Declared before _dumper, whose massive sync uses it.
      const std::shared_ptr< insert_autovacuum_restorer > _insert_autovacuum;
      const massive_sync_vacuum::settings _massive_sync_vacuum;
      const massive_sync_pacing::settings _massive_sync_pacing;
      /// where massive sync pacing's release is measured from during a replay; 0: not in a replay, or not known
      uint32_t _replay_target = 0;
      /// the replay is the whole massive sync: hived does not go on to a P2P sync after it
      bool _replay_ends_sync = false;
      /// paces the massive sync from its first dumper to its end, across a replay's switch to a P2P sync
      std::shared_ptr< massive_sync_pacing > _pacing;

      hive::chain::database::signal_connection_ptr _on_irreversible_block_conn;
      std::shared_ptr< data_dumper > _dumper;
      std::shared_ptr< flush_trigger > _trigger;
      int32_t _irreversible_block_num;
      /// A previous run left the hafd indexes dropped (interrupted massive sync);
      /// re-dumping over its data via P2P would corrupt it (issue #340).
      bool _prior_massive_sync_interrupted = false;
      /// Highest block committed to hafd.blocks by previous runs, read at startup;
      /// P2P entry that would re-dump at or below it is refused (issue #340).
      uint32_t _psql_head_at_startup = 0;
      indexes_controler _indexes_controler;
      write_ahead_log_manager& _write_ahead_log;

      fc::time_point _start_state_time;

      mutable std::optional< INDEXATION > _cached_state_value;
  };

} // namespace hive::plugins::sql_serializer
