#include <cstdint>
#include <hive/plugins/sql_serializer/livesync_data_dumper.h>
#include <hive/plugins/sql_serializer/exit_codes.hpp>
#include <transactions_controller/transaction_controllers.hpp>

#include <hive/chain/database.hpp>
#include <hive/chain/notifications.hpp>
#include <hive/utilities/failure_exit.hpp>
#include <hive/utilities/signal.hpp>

#include <fc/thread/thread.hpp>

namespace hive{ namespace plugins{ namespace sql_serializer {

  livesync_data_dumper::livesync_data_dumper(
      const std::string& db_url
    , const appbase::abstract_plugin& plugin
    , hive::chain::database& chain_db
    , appbase::application& app
    , uint32_t operations_threads
    , uint32_t transactions_threads
    , uint32_t account_operation_threads
    , uint32_t psql_first_block
    , write_ahead_log_manager& write_ahead_log
    , uint32_t pruning
    , uint32_t wal_queue_depth
    , bool lite_mode
    )
  : _plugin( plugin )
  , _chain_db( chain_db )
  , app(app)
  , transactions_controller(transaction_controllers::build_own_transaction_controller(db_url, "Livesync dumper", app))
  , _psql_first_block( psql_first_block )
  , _write_ahead_log(write_ahead_log)
  , _processing_thread(transactions_controller, write_ahead_log, app, pruning, wal_queue_depth)
  , _pruning(pruning)
  , _lite_mode(lite_mode)
  {
    auto blocks_callback = [this]( std::string&& _text ){
      _block = std::move( _text );
    };

    auto transactions_multisig_callback = [this]( std::string&& _text ){
      _transactions_multisig = std::move( _text );
    };

    auto accounts_callback = [this]( std::string&& _text ){
      _accounts = std::move( _text );
    };

    auto applied_hardforks_callback = [this]( std::string&& _text ){
      _applied_hardforks = std::move( _text );
    };

    constexpr auto ONE_THREAD_WRITERS_NUMBER = 4;
    auto NUMBER_OF_PROCESSORS_THREADS = ONE_THREAD_WRITERS_NUMBER + operations_threads + transactions_threads + account_operation_threads;
    auto execute_push_block = [this](block_num_rendezvous_trigger::BLOCK_NUM _block_num ){
      if ( !_block.empty() ) {
        // Pre-allocate buffer for SQL command to reduce allocations
        // Typical block SQL command is ~64KB, reserve extra for safety
        const std::string& transactions_str = _transaction_writer->get_merged_strings();
        const std::string& operations_str = _operation_writer->get_merged_strings();
        const std::string& account_operations_str = _account_operations_writer->get_merged_strings();

        const size_t estimated_size = 128 + _block.size() + transactions_str.size() +
                                      _transactions_multisig.size() + operations_str.size() +
                                      _accounts.size() + account_operations_str.size() +
                                      _applied_hardforks.size();

        std::string sql_command;
        sql_command.reserve(estimated_size);

        sql_command += _lite_mode ? "SELECT hive.push_block_lite(" : "SELECT hive.push_block(";
        sql_command += _block;
        sql_command += "::hafd.blocks,ARRAY[";
        sql_command += transactions_str;
        sql_command += "]::hafd.transactions[],ARRAY[";
        sql_command += _transactions_multisig;
        sql_command += "]::hafd.transactions_multisig[],ARRAY[";
        sql_command += operations_str;
        sql_command += "]::hafd.operations[],ARRAY[";
        sql_command += _accounts;
        sql_command += "]::hafd.accounts[],ARRAY[";
        sql_command += account_operations_str;
        sql_command += "]::hafd.account_operations[],ARRAY[";
        sql_command += _applied_hardforks;
        sql_command += "]::hafd.applied_hardforks[])";

        _processing_thread.enqueue(std::move(sql_command));
        _last_dumped_block = _block_num;
      }
      _block.clear();
      _transactions_multisig.clear();
      _accounts.clear();
      _applied_hardforks.clear();
    };
    auto api_trigger = std::make_shared< block_num_rendezvous_trigger >( NUMBER_OF_PROCESSORS_THREADS, execute_push_block );

    _block_writer = std::make_unique<block_data_container_t_writer>(blocks_callback, "Block data writer", "block", api_trigger, app);
    _transaction_writer = std::make_unique<transaction_data_container_t_writer>(transactions_threads, "Transaction data writer", "trx", api_trigger, app);
    _transaction_multisig_writer = std::make_unique<transaction_multisig_data_container_t_writer>(transactions_multisig_callback, "Transaction multisig data writer", "trx_multi", api_trigger, app);
    _operation_writer = std::make_unique<operation_data_container_t_writer>(operations_threads, "Operation data writer", "op", api_trigger, app);
    _account_writer = std::make_unique<accounts_data_container_t_writer>(accounts_callback, "Accounts data writer", "account", api_trigger, app);
    _account_operations_writer = std::make_unique< account_operations_data_container_t_writer >(account_operation_threads, "Account operations data writer", "account_op", api_trigger, app);
    _applied_hardforks_writer = std::make_unique< applied_hardforks_container_t_writer >(applied_hardforks_callback,"Applied hardforks data writer", "hardfork", api_trigger, app);

    connect_irreversible_event();
    if ( !_lite_mode ) {
      connect_fork_event();
      connect_block_fail_event();
    }

    ilog( "livesync dumper created" );
  }

  livesync_data_dumper::~livesync_data_dumper() {
    ilog( "livesync dumper is closing..." );
    disconnect_irreversible_event();
    disconnect_fork_event();
    disconnect_block_fail_event();
    try {
      join();
    } FC_CAPTURE_AND_LOG(())
    ilog( "livesync dumper closed" );
  }

  void livesync_data_dumper::trigger_data_flush( cached_data_t& cached_data, int last_block_num ) {
    FC_ASSERT( cached_data.blocks.size() == 1, "LIVE sync can only process one block" );
    _currently_processing_block = last_block_num;
    _block_writer->trigger( std::move( cached_data.blocks ), last_block_num );
    _operation_writer->trigger( std::move( cached_data.operations ), last_block_num );
    _transaction_writer->trigger( std::move( cached_data.transactions ), last_block_num);
    _transaction_multisig_writer->trigger( std::move( cached_data.transactions_multisig ), last_block_num );
    _account_writer->trigger( std::move( cached_data.accounts ), last_block_num );
    _account_operations_writer->trigger( std::move( cached_data.account_operations ), last_block_num );
    _applied_hardforks_writer->trigger( std::move(cached_data.applied_hardforks ), last_block_num );

    _block_writer->complete_data_processing();
    _operation_writer->complete_data_processing();
    _transaction_writer->complete_data_processing();
    _transaction_multisig_writer->complete_data_processing();
    _account_writer->complete_data_processing();
    _account_operations_writer->complete_data_processing();
    _applied_hardforks_writer->complete_data_processing();
    _currently_processing_block = 0;
  }

  void livesync_data_dumper::cancel() {
    cancel_processors(
      *_block_writer,
      *_transaction_writer,
      *_operation_writer,
      *_transaction_multisig_writer,
      *_account_writer,
      *_account_operations_writer,
      *_applied_hardforks_writer
    );
  }

  void livesync_data_dumper::join() {
    join_processors(
        *_block_writer
      , *_transaction_writer
      , *_transaction_multisig_writer
      , *_operation_writer
      , *_account_writer
      , *_account_operations_writer
      , *_applied_hardforks_writer
    );
  }

  void livesync_data_dumper::on_irreversible_block( uint32_t block_num ) {
    if ( _lite_mode ) {
      // In lite mode, push_block_lite already updates consistent_block
      return;
    }

    // if sync has started not from first block (option psql-first-block), then
    // it may happen that we got irreversible block
    // event for blocks which are not dumped to the database
    if ( block_num >= _psql_first_block )
    {
      _processing_thread.enqueue("SELECT hive.set_irreversible(" + std::to_string(block_num) + ")");
    }
  }

  void livesync_data_dumper::on_switch_fork( uint32_t block_num ) {
    _processing_thread.enqueue("SELECT hive.back_from_fork(" + std::to_string(block_num) + ")");
  }

  void livesync_data_dumper::on_block_fail( uint32_t block_num ) {
    // sometimes block apply may fail in the last step, when some plugin throw an exception
    // when servicing on_post_apply signal, it is possible that we already passed this block
    // to wal (or even dump to the db), applications could already process it, so we cannot simply
    // remove it from db, we need to start an artificial fork to allow apps to rewind from it
    uint32_t processing_block = _currently_processing_block.load();
    ilog("on_block_fail(${b}): processing=${p}, last_dumped=${l}",
         ("b", block_num)("p", processing_block)("l", _last_dumped_block));
    if ( processing_block != block_num && _last_dumped_block != block_num ) {
      ilog("on_block_fail(${b}): block was not yet dumped to DB, no cleanup needed",
           ("b", block_num));
      return;
    }

    ilog("on_block_fail(${b}): triggering back_from_fork(${target}) to rewind dumped block",
         ("b", block_num)("target", block_num - 1));
    _processing_thread.enqueue("SELECT hive.back_from_fork(" + std::to_string(block_num-1) + ")");
  }

  void livesync_data_dumper::connect_irreversible_event() {
    if ( _on_irreversible_block_conn ) {
      return;
    }

    _on_irreversible_block_conn = _chain_db.add_irreversible_block_handler(
      [this]( uint32_t block_num ){ on_irreversible_block( block_num ); }
      , _plugin
      );
  }

  void livesync_data_dumper::disconnect_irreversible_event() {
    hive::utilities::disconnect_signal(_on_irreversible_block_conn);
  }

  void livesync_data_dumper::connect_fork_event() {
    if ( _on_switch_fork_conn ) {
      return;
    }

    _on_switch_fork_conn = _chain_db.add_switch_fork_handler(
      [this]( uint32_t block_num ){ on_switch_fork( block_num ); }
      , _plugin
    );
  }

  void livesync_data_dumper::connect_block_fail_event() {
    if ( _on_block_fail_conn ) {
      return;
    }

    _on_block_fail_conn = _chain_db.add_fail_apply_block_handler(
            [this]( const hive::chain::block_notification& note ){ on_block_fail( note.block_num ); }
            , _plugin
    );
  }

  void livesync_data_dumper::disconnect_fork_event() {
    hive::utilities::disconnect_signal(_on_switch_fork_conn);
  }

  void livesync_data_dumper::disconnect_block_fail_event() {
    hive::utilities::disconnect_signal(_on_block_fail_conn);
  }

  livesync_data_dumper::processing_thread::processing_thread(std::shared_ptr<transaction_controllers::transaction_controller> transactions_controller,
                                                             write_ahead_log_manager& write_ahead_log,
                                                             appbase::application& app,
                                                             uint32_t pruning,
                                                             size_t max_queue_depth) :
    _max_queue_depth(max_queue_depth),
    _transactions_controller(transactions_controller),
    _write_ahead_log(write_ahead_log),
    _app(app),
    _pruning(pruning)
  {
    ilog("WAL processing thread created with max queue depth: ${depth}", ("depth", _max_queue_depth));
    _future = std::async([this]() { run(); });
  }

  livesync_data_dumper::processing_thread::~processing_thread()
  {
    ilog("Calling wal thread shutdown");
    shutdown();
    ilog("Waiting for wal thread future");
    _future.wait();
    ilog("exiting destructor");
  }

  void livesync_data_dumper::processing_thread::run()
  {
    fc::set_thread_name("sql[wal proc]");
    fc::thread::current().set_name("sql[wal proc]");
    ilog("Starting hived->postgresql write-ahead log processing thread");
    BOOST_SCOPE_EXIT(void) { ilog("Exiting hived->postgresql write-ahead log processing thread"); } BOOST_SCOPE_EXIT_END
    for (;;)
    {
      // dequeue every queued command into commands_to_run, waiting if the queue is empty.
      // They run in one transaction: each commit waits for its WAL flush and, because hive.push_block and
      // hive.set_irreversible NOTIFY, for PostgreSQL's cluster-wide notify lock, which every HAF instance on
      // the server takes in turn. Committing a backlog command by command under I/O load made catching up,
      // and draining the queue at shutdown, take many seconds.
      std::deque<sql_command_with_sequence_t> commands_to_run;
      {
        std::unique_lock<std::mutex> lock(_mutex);
        _condition_variable.wait(lock, [&](){ return _shutdown_requested || !_command_queue.empty(); });
        // if shutdown is requested, continue processing the queue until it's empty, then exit.
        // an earlier version had this condition: if (_shutdown_requested), which made for a quicker shutdown
        if (_command_queue.empty())
        {
          ilog("Terminating hived->postgresql write-ahead log processing because shutdown was requested");
          break;
        }
        else if (_shutdown_requested)
          ilog("Dumping wal as part of shutdown: ${n} commands", ("n", _command_queue.size()));

        commands_to_run.swap(_command_queue);
      }
      _condition_variable.notify_one();
      const write_ahead_log_manager::sequence_number_t last_sequence_number = commands_to_run.back().first;
      dlog("processing thread is working on ${n} transactions with sequence numbers up to ${seq}", ("n", commands_to_run.size())("seq", last_sequence_number));

      // execute the commands
      try
      {
        // The commands and the sequence number commit together, so a batch whose connection is lost runs again whole
        transaction_controllers::run_transaction(*_transactions_controller, [this, &commands_to_run, last_sequence_number](transaction_controllers::transaction& transaction) {
          bool prune = false;
          for (const auto& command : commands_to_run)
          {
            transaction.exec(command.second);
            prune = prune || command.first % 10 == 0;
          }
          transaction.exec("SELECT hive.update_wal_sequence_number(" + std::to_string(last_sequence_number) + ")");
          if ( _pruning > 0 && prune ) {
              transaction.exec("SELECT hive.prune_blocks_data(" + std::to_string(_pruning) +");");
          }
        });
      }
      catch (const pqxx::failure& ex)
      {
        elog("Write-ahead log processor detected SQL error: ${what}", ("what", ex.what()));
        hive::utilities::request_failure_exit( _app, SYNC_FAILED_EXIT_CODE );
        throw;
      }
      catch (const fc::exception& ex)
      {
        elog("Write-ahead log processor detected error: ${ex}", (ex));
        hive::utilities::request_failure_exit( _app, SYNC_FAILED_EXIT_CODE );
        throw;
      }
      catch (const std::exception& ex)
      {
        elog("Write-ahead log processor detected error: ${what}", ("what", ex.what()));
        hive::utilities::request_failure_exit( _app, SYNC_FAILED_EXIT_CODE );
        throw;
      }
      catch (...)
      {
        elog("Write-ahead log processor detected unknown error");
        hive::utilities::request_failure_exit( _app, SYNC_FAILED_EXIT_CODE );
        throw;
      }

      // notify the WAL that we've completed them
      _write_ahead_log.transaction_completed(last_sequence_number);
    }
  }

  void livesync_data_dumper::processing_thread::enqueue(std::string&& sql_command)
  {
    if (_write_ahead_log.is_open())
    {
      // first, write it to the write ahead log and flush to disk
      write_ahead_log_manager::sequence_number_t sequence_number = _write_ahead_log.store_transaction(sql_command);

      // now we can add it to the queue and let it be processed later
      {
        std::unique_lock<std::mutex> lock(_mutex);
        _condition_variable.wait(lock, [&](){ return _command_queue.size() < _max_queue_depth; });
        _command_queue.emplace_back(sequence_number, std::move(sql_command));
      }
      _condition_variable.notify_one();
    }
    else
    {
      // no reason to jump threads, just process the sql command here
      transaction_controllers::run_transaction(*_transactions_controller, [&sql_command](transaction_controllers::transaction& transaction) {
        transaction.exec(sql_command);
      });
    }
  }

  void livesync_data_dumper::processing_thread::shutdown()
  {
    {
      std::unique_lock<std::mutex> lock(_mutex);
      _shutdown_requested = true;
    }
    ilog("notify condition_variable for shutdown");
    _condition_variable.notify_one();
  }

}}} // namespace hive::plugins::sql_serializer


