# SQL_SERIALIZER
The sql_serializer is a hived plugin which is responsible for dumping block data to the hive_fork_manager and informs it about the occurence of important events related to block processing (for example, when a block becomes irreversible or when a micro-fork occurs that reverts blocks that have been added to the HAF database).

## Build
Like other hived plugins, the sql_serializer is compiled during compilation of the hived program itself.
There is a trick which allows for this: cmake scripts create a symbolic
link to sql_serializer sources in `hive/libraries/plugins`, then the cmake script of the hive submodule finds the plugin's sources together with sql_serializer by following the symbolic link.

## Setup
You need to add the sql_serializer plugin and associated parameters to the hived node's `config.ini` file to enable the plugin.

```
plugin = sql_serializer
psql-url = dbname=block_log user=my_hived_role password=pass hostaddr=127.0.0.1 port=5432
psql-index-threshold = 1000000
psql-operations-threads-number = 5
psql-transactions-threads-number = 2
psql-account-operations-threads-number = 2
psql-enable-account-operations-dump = true
psql-force-open-inconsistent = false
psql-livesync-threshold = 100000
psql-prune-blocks = 0
```

## Parameters
The sql_serializer extends hived with these new parameters:
* **psql-url** contains information needed to connect to the HAF database
    - *dbname* name of the HAF database on the PostgreSQL cluster
    - *user* a Postgres role name used to connect to the database (by default it should be a hived builtin role)
    - *hostaddr* an internet address of the PostgreSQL cluster
    - *port* a TCP port on wich the PostgreSQL cluster is listening

  ```
  Example:
  psql-url = dbname=block_log user=my_hived_role password=pass hostaddr=127.0.0.1 port=5432
  ```
* **psql-index-threshold** [default: 1'000'000] tells the sql_serializer to enter massive sync mode if more than this number of blocks need to be processed when hived is restarted. The sql_serializer can process blocks much faster in massive sync mode, but there is a potential performance tradeoff in operating in massive sync mode versus live sync mode, because the sql indexes in the HAF database must be deleted to enter massive sync mode and they must be rebuilt when the sql_serializer exits massive sync mode (and rebuilding these indexes takes a significant amount of time). In other words, psql-index-threshold is the limit of the number of unprocessed blocks that will be synchronized slowly with enabled indexes. *Question: how is the number of unprocessed blocks determined?*
* **psql-massive-index-policy**[default: drop-all] which indexes of the irreversible tables (`hafd.blocks`, `transactions`, `transactions_multisig`, `operations`, `applied_hardforks`, `accounts`, `account_operations`) are dropped when the sql_serializer enters massive sync mode (see [Massive sync index policy](#massive-sync-index-policy)):
  * `drop-all` drops all of them; applications wait until all are rebuilt at the end of the sync.
  * `keep-monotonic` drops only the indexes classified `defer` and keeps the `keep` ones, so applications that opted in can process blocks while hived replays.
* **psql-index-build-finalizing-distance**[default: 1000] the live-sync index monitor starts no `CREATE INDEX CONCURRENTLY` of an app-registered index while a context, attached or detached, is finalizing its sync: flagged with `hive.app_set_finalizing`, or in a massive-sync stage at most this many blocks behind the irreversible head. A build already running is not cancelled.
* **psql-index-build-max-deferral**[default: 21600] seconds after its registration an app-registered index stops waiting for finalizing contexts and is built anyway.
* **psql-index-monitor-retry-budget**[default: 900] seconds the live-sync index monitor (the `haf_monitor` thread, which creates app-registered indexes and runs vacuum requests) keeps reconnecting, with backoff of up to 60 s, after losing its database connection. Block processing is unaffected meanwhile. When the connection stays unusable for longer than the budget, hived logs the last error and shuts down gracefully.
* **psql-recovery-wait**[default: 3600] seconds hived's database writers keep reconnecting, after losing their connections, while PostgreSQL refuses connections because it is starting up or in crash recovery (SQLSTATE 57P03: "the database system is in recovery mode", "not yet accepting connections"). This happens when any backend, e.g. an application's, crashes: the postmaster ends every session and replays its WAL, which on a large database takes minutes. hived logs the wait every 30 s and, once PostgreSQL accepts connections again, resumes where it was, without a restart and without `psql-force-open-inconsistent`: each transaction whose connection was lost is run again whole, unless `txid_status` shows its commit went through, and every transaction commits synchronously, so no commit that returned is lost in the crash. If PostgreSQL still refuses connections after the wait, hived logs it and shuts down. Other connection failures, e.g. a server that is down, are retried 100 times, every 0.5 s, as before; 0 retries the recovery errors the same way.
* **psql-operations-threads-number**[default: 5] the number of threads used to dump blockchain operations to the database. Operations are the biggest part of the blockchain data, so by default more threads are assigned to process them. Operations are grouped into tuples which are dumped concurrently to the HAF database.
* **psql-transactions-threads-number**[default: 2] the number of threads used to dump transactions to the database.
* **psql-account-operations-threads-number**[default: 2] the number of threads used to dump account operations to the database.
* **psql-enable-account-operations-dump**[default: true] if true, account operations will be dumped to the database as part of the serialization process. Accounts will be dumped to database regardless of this setting.
* **psql-force-open-inconsistent**[default: false] if true, the plugin will connect and repair a HAF database when the database is in an inconsistent state. Motivation for this flag: Hived may crash while serializing blocks to the database, potentially leaving the database in an inconsistent state where the data from a block has only been partially written to the database. In this case, the database will contain sufficient information about the inconsistent data to enable the hive fork manager to repair the database so that hived can resume filling it, but the repair may take a very long time. Therefore, by default hived will abort its operation when it opens an inconsistent HAF datagbase instead of repairing it. To explicitly start the database repair action, set this flag to true.
* **psql-livesync-threshold**[default: 0] limit of number of blocks required to sync to reach the network HEAD_BLOCK. After starting the HAF, if the number of blocks to sync is 
  greater than the limit, then synchronization process will move through massive sync states (reindex and p2p), otherwise it will immediately transition to the 'live' state, facilitating testing in that state
* **psql-first-block**[default: 1] Start collect information about blocks staring from a given block num or from first block
  after entering into live sync. Accounts (table hafd.accounts) are filled with all data regardless if they are created before first synced block.
  When there are blocks already dumped, then the limit is omitted.
* **psql-prune-blocks** [default: 0] if set to a value greater than 0, enables pruning of older blocks from the database. Blocks older than
  the specified value (e.g., `psql-prune-blocks=10000` keeps the latest 10,000 blocks) will be removed. If set to 0, no pruning is performed, retaining all blocks indefinitely.
* **psql-contexts-compaction-threshold**[default: 64] while hived is live (never during a replay or massive sync), `hafd.contexts` is rewritten with `VACUUM FULL` once its heap has more pages than this; 0 disables the compaction. Plain `VACUUM` cannot shrink the table (`vacuum_truncate=false`). The rewrite runs on its own thread and connection: it first takes the advisory key `hive.contexts_compaction_gate_key()` exclusively, which holds new applications' iterations back, then runs `VACUUM FULL hafd.contexts`. It never queues for the key, since a queued exclusive request would make every application's next iteration wait behind it: it polls `pg_try_advisory_lock` every 50 ms, which succeeds only at a moment no iteration is running. A rewrite that gets neither within the timeouts below is skipped and retried at a later block (never the block during which it ran); after 100 consecutive skips each further skip is logged as a warning. An error is logged and the compaction is retried at a later block on a new connection. Each rewrite logs the pages before and after, the gate wait and the rewrite time. At shutdown hived cancels a compaction query in progress.
* **psql-contexts-compaction-gate-timeout**[default: 5000] milliseconds a compaction of `hafd.contexts` polls for the gate. Must be greater than 0.
* **psql-contexts-compaction-lock-timeout**[default: 100] milliseconds `VACUUM FULL hafd.contexts` waits for its table lock. Must be greater than 0. It bounds only that wait: once the lock is granted, hived's own statements on the table and new applications' iterations wait for the whole rewrite, which can take hundreds of milliseconds the first time a large bloated table is compacted.
* **psql-massive-sync-vacuum**[default: true] during a massive sync (replay or P2P sync) hived vacuums the tables it fills itself, on its own thread and connection: `VACUUM (FREEZE)` of `hafd.operations`, `hafd.transactions` and `hafd.blocks` and a plain `VACUUM` of `hafd.account_operations` (its reorder after the sync rewrites it frozen), listed by `hive.massive_sync_vacuums()`. A pass runs, after the writers have committed their batches, each time the four tables have grown by `psql-massive-sync-vacuum-span-mb` (by default a quarter of `shared_buffers`) since the last one, so the pages it freezes or marks all-visible are mostly still dirty in shared buffers and are not written a second time; a pass still running when more batches are committed covers them all in the next one, so the writers never wait for it. Each pass logs a `PROFILE: Massive sync vacuum up to block ...` line with its span in pages and MB and its duration, and a last pass runs when the sync ends (not at shutdown). Rows an open snapshot, for example an application's, can still see are left unmarked; the next pass revisits them, since `VACUUM` skips only the pages the visibility map already has, and what the last pass left is covered by the freeze hived requests after a sync that dropped the indexes, or by insert autovacuum once it is back on. Meanwhile insert autovacuum of the four tables is off (`autovacuum_vacuum_insert_threshold = -1`, `hive.disable_insert_autovacuum_of_irreversible()`); hived resets it (`hive.restore_insert_autovacuum_of_irreversible()`) when the massive sync ends, also when it is stopped, and at every start, so a sync that crashed or was killed does not leave it off; at start it alters only the tables that still have it off, and none when there is none. Each of these `ALTER TABLE`s waits at most 3 s for its table's lock, which a running `VACUUM` (also an anti-wraparound autovacuum), `ANALYZE` or `CREATE INDEX` holds for as long as it runs, so hived never waits for them: a table it could not lock when a sync starts keeps its insert autovacuum for that sync, and one it could not reset is logged as a warning naming the sessions holding the lock (pid, backend type, lock mode and, when hived's role may see it, the query) and retried on a thread of its own every 30 s until insert autovacuum is back on. Their `autovacuum_vacuum_insert_scale_factor` stays as it is. `false` turns both off: the tables are left to autovacuum, and hived does not touch their autovacuum settings.
* **psql-massive-sync-vacuum-span-mb**[default: 0] the span of a `psql-massive-sync-vacuum` pass: the MB the four tables grow between passes, converted to pages with `block_size` (at least 1 MB). `0` keeps a quarter of `shared_buffers`. The startup line `Massive sync vacuum passes run every N pages (M MB) the tables grow, ...` says whether the span was set by this option or taken from `shared_buffers`. Only the span changes: the freeze or plain vacuum of each table, the last pass at the end of the sync, the writers never waiting for a pass and the handling of insert autovacuum stay the same. A short span (for example about the data of the maximum lead of applications paced with `psql-massive-sync-pacing`) freezes pages and marks them all-visible before applications close to the head read them, so their reads do not dirty them again setting hint bits; the cost is more passes, each re-reading the tables' visibility maps, and more WAL for the freezes. A span larger than the default lets pages leave shared buffers before their pass, which writes them a second time.
* **psql-massive-sync-pacing**[default: true] during a massive sync (replay or P2P sync) hived keeps its head within a maximum lead of the application contexts registered with `hive.app_set_massive_sync_pacing( _context, _max_lead_blocks )`, which are not in their `live` stage, attached or detached (an application runs its massive sync detached) (`hive.massive_sync_pacing_contexts()`; hived reads `hive.massive_sync_contexts()`, which also returns the contexts not live that registered no maximum lead). Before handing a batch of blocks to its writers, hived reads the contexts, at most once per batch the writers have committed since the last reading. When a context trails the head committed by `hive.end_massive_sync` (`hafd.hive_state.consistent_block`, the blocks applications can process) by more than its maximum lead, hived stops dispatching batches, so its block application stops too, through the writers' bounded queues. It reads the contexts again every second and resumes once every context that held the pause is within 75% of its maximum lead. The lead is measured against the last block the context may be given now (`available_block`): the committed head, so a pause never waits for blocks the application cannot see yet, or, for a consumer the operation stage holds back (`psql-operation-stage`), the last staged chunk boundary below it, so the head stays within the maximum lead plus that hold (at most 19,999 blocks). The batches already handed to the writers when a pause begins are still written, so the head can exceed the maximum lead by them (up to a few batches of 1000 blocks). A pause logs a line naming the context, its block, the block it may be given, the head, the maximum lead and the watermark, and its end a `PROFILE: Massive sync pacing paused block dumping for ...` line with the duration and the context's block and the head at its start and end. A clearing of the registration (`hive.app_clear_massive_sync_pacing`) or a switch to the live stage ends the pause at the next reading; a detach does not. A registered context that processes no blocks (`processing_blocks` false: it is finalizing, `hive.app_set_finalizing`, or in a massive stage other than the one of its stages furthest from the head, which applications enter near the head to restore their indexes, like hivemind's `MASSIVE_WITH_INDEXES`) is not paced, and ends a pause it held at the next reading; hived logs `Massive sync pacing does not pace context <name>: at block <b>, in its stage <stage>, ...` when it stops pacing it and `Massive sync pacing paces context <name> again: ...` when it processes blocks again. A reading that fails is logged once and does not pause; a shutdown ends a pause within a second. Live sync is never paced. Nothing is registered by default. `false` ignores every registration. From the same readings, so with no reading of its own, hived logs how far apart the contexts not live are, registered or not: at most once a minute (the contexts are read only when a batch has been committed since the last reading), and at every pause start and end, `PROFILE: Massive sync context spread: <spread> blocks between <slowest> at block <b0> and <fastest> at block <b1>, HAF's head <head>, among the <k> contexts from block 1 to the head (<z> at block 0 not counted); <n> contexts not live: <name> at <block> (lag <lag>[, max lead <max_lead>]), ...[; <w> waiting for their start block: <name> (starts at <block + 1>), ...]`. The contexts are listed the furthest behind first; `<spread>` is `<b1> - <b0>`, `<head>` is the committed head and each `<lag>` is `<head> - <block>`; `max lead` appears only for a registered context. The spread counts only the contexts at a block from 1 to the head: a context at block 0 has processed no block yet and is listed with its lag, and a context past the head (registered with a start block HAF has not reached) is listed apart as waiting for its start block, with no lag. When no context is from block 1 to the head, the line begins `no context between block 1 and HAF's head <head> (<z> at block 0 not counted)`. Nothing is logged while no context is out of its `live` stage, or while the contexts cannot be read. `false` also turns this line off.
* **psql-massive-sync-pacing-max-pause**[default: 1800] seconds a registered context may hold block dumping without a break before hived ignores it, with one warning naming the context, its block and its stage, so an application that stopped cannot stall hived. A context that has not started (`current_block_num` 0) counts as not advancing. An ignored context is paced again once it is within 75% of its maximum lead, or after it is cleared or live and registered again.
* **psql-massive-sync-pacing-release-distance**[default: 2000000] pacing ends once HAF's committed head is within this many blocks of the block the massive sync ends at, so that HAF reaches it and starts its index phase while the paced applications finish their last stretch. In a replay that block is the block log's head, or the block hived stops at (`--stop-at-block`, `--exit-at-block`) when lower; in a P2P sync it is the network head, estimated from the head block's time and re-read at each check. hived logs `Massive sync pacing ends: HAF's head <head> is within <distance> blocks of block <target>, where this massive sync ends, ...` once; the contexts are still read, at most once a minute, for the `PROFILE: Massive sync context spread` line. A replay that continues into a P2P sync paces the P2P sync anew. The default matches the distance from the head at which hivemind leaves its first massive stage to restore its indexes; it is not a measured optimum. `0` paces to the end.
* **psql-massive-sync-pacing-dense-ops-per-block**[default: 20] makes the maximum lead of `psql-massive-sync-pacing` density-aware: a context registered with a maximum lead of N blocks may also trail by N times this many operations, the rows of `hafd.operations` in the blocks it trails by, which hived counts as it hands each batch to its writers. A context holds block dumping only while it trails by more than both, and is within 75% of its maximum lead once it is within 75% of either. So where the chain has more operations per block than this (on mainnet from about block 13M) the blocks bound the lead as before, and in the sparse early chain, where applications take very large block ranges per batch, the context may trail by as many blocks as hold the operations instead of being held in small steps. Blocks dumped before hived started are not counted, so after a restart a context still behind them is bounded by the blocks alone until it passes them. The pause, resume and ignore lines and the `PROFILE: Massive sync context spread` line report each paced context's lead in blocks and operations and its maximum lead in blocks and operations, with the blocks the operations allow (`effective`). `0` bounds the lead by the blocks alone.
* **psql-operation-stage**[default: true] hived stages, once, the operations the contexts that consume the shared operation stage are about to read, so that they do not each scan and copy the same ranges of `hafd.operations`. A consumer is a context that called `hive.app_attach_staged_operations` and is not in its `live` stage, attached or detached (`hive.operation_stage_consumers`). Each 10,000-block range (blocks `k * 10000 + 1 .. (k + 1) * 10000`) at or below the committed head (`hafd.hive_state.consistent_block`), from the slowest consumer's up to 20,000 blocks past the fastest's, is loaded into an UNLOGGED chunk table `hafd.operation_stage_chunk_<first block>` and registered in `hafd.operation_stage_chunks`, in the transaction that creates the chunk, by a `COPY ... FREEZE` streamed from a second connection (as the copy-back of `hafd.account_operations` is), so its rows are frozen and readers never set hint bits on them. The stage serves the consumers' massive sync, not hived's: it runs the same while hived is in a massive sync (replay or P2P sync) or live, including when hived starts live, since applications usually finish their massive sync after hived. A chunk is dropped once every consumer has passed it, with a lock timeout of 1 s: a chunk a reader holds is kept and dropped by a later step. The stager runs every 2 s on a thread and connections of its own, so the writers, in massive sync or live, never wait for it. A chunk can be loaded only once HAF has dumped all its blocks, so a consumer that keeps up with HAF would always reach a chunk before it is staged and read `hafd.operations` itself. While there are consumers, HAF is not live and its committed head moved within the last 30 s, the stager therefore holds its consumers back: it holds the advisory lock `hive.operation_stage_hold_key()` on its control connection, and `hive.app_next_iteration` and `hive.app_next_block` give a consumer blocks only up to `hive.operation_stage_hold( <its block> )`, the last block of the last whole chunk at or below the committed head once that chunk is staged (or the consumer is past it), and the chunk boundary before it until then. A consumer that keeps up with HAF thus waits at a chunk boundary for the next chunk to be dumped and staged, and is never held more than 19,999 blocks behind the head; massive sync pacing measures its lead from there, unless it has read past its hold on its own (not through those functions), when it measures it from the head as before. A stopped or failed stager drops the lock with its connection, and a head that does not move for 30 s (a replay stopped at its last block, a long pacing pause) ends the hold, so the consumers can always reach the head. It logs `The operation stage holds its consumers back ...` and `The operation stage stops holding its consumers back: <why>`. Every 60 s, when consumers attached ranges since the last line, it logs how many of each consumer's attaches the stage covered and how many fell back to `hafd.operations`, recorded by `hive.app_attach_staged_operations` in `hafd.operation_stage_attaches`: `PROFILE: The operation stage's coverage of the consumers' attaches over the last <s> s: <context> <covered> covered, <fallback> fallback (<percent>%), since hived started <covered> covered, <fallback> fallback (<percent>%); ...`. A consumer whose chunks need more than `psql-operation-stage-cap-mb` is ignored, and reads `hafd.operations` itself; with hysteresis, so that a consumer paced at the cap is not retained and ignored by turns, it is retained again only once it needs 30,000 blocks' worth of chunks less than the cap, or no more than the consumer that needs least. It logs `The operation stage starts: ...` when consumers appear, `The operation stage ignores <n> of its <m> consumers: ...` with their names whenever the ignored ones change, `PROFILE: The operation stage loaded <chunk> with blocks <first>..<last>: <rows> rows, <MB> MB, <s> s` per chunk, the chunks it drops, and `The operation stage stops: no context consumes it`. Once no consumer is left (each is live), it drops every chunk, including those left by an earlier run or held by a reader at an earlier step, retrying the held ones every 2 s; then, until a consumer appears, each step only reads the consumers, and loads and logs nothing but the coverage of attaches left. A shutdown leaves the chunks for the next start; a crash empties them with the registry. A failed step is logged and retried by the next one. `false` never stages and never holds the consumers back, so they read `hafd.operations` themselves; their attaches are still recorded, and nothing counts them.
* **psql-operation-stage-cap-mb**[default: 0] MB the chunks of `psql-operation-stage` may take. A consumer whose remaining chunks, up to the stage's front, would take more is ignored (logged) until it catches up: the chunks only it needs are dropped and it reads `hafd.operations` itself. `0` takes 3% of `shared_buffers`.

## Filter parameters
* **psql-enable-filter**[default: true] enable filtering accounts and operations
* **psql-track-account-range**[default: empty] defines a range of accounts to track as a json pair [\"from\",\"to\"] [from,to]. Can be specified multiple times.
* **psql-track-operations**[default: empty] defines operations' types to track. Can be specified multiple times.
* **psql-track-body-operations**[default: empty] for a type of operation it's defined a regex that filters body of operation and decides if it's excluded. Can be specified multiple times. A complex regex can cause slowdown or processing can be even abandoned due to complexity
1) All psql-track* parameters are connected by AND operator.
2) Examples regarding **psql-track-body-operations** are presented in src/filter_utils/examples.info
3) There is a tool `op_body_filter` in src/filter_utils/ that can be used during a regex creation

### Example hived command

	./hived --replay-blockchain --stop-at-block 5000000 --exit-before-sync -d ../../../datadir --force-replay --psql-index-threshold 65432

## How the sql_serializer serializes blockchain data
The sql_serializer is connected to the internal database of the hived node (aka chainbase) by event notifications (boost signals). These signals notify the sql_serializer about the starting/ending of the reindex process (i.e. replay of a block_log file) and when new block data has been added to the state of chainbase from the peer-to-peer network.

### Serialization modes
The sql_serializer works in different modes when the node is: reindexing blocks from the block_log, syncing old blocks from the P2P network, and when it is live syncing recently generated blocks (i.e. it is processing blocks that are no more than 1 minute older than the network's head block). This is an important aspect of the sql_serializer's operation because it is strongly connected with the speed at which blocks can be added to the HAF database.
Because of synchronization performance in each state SQL indexes and foreign keys may be disabled or enabled.
Below is a state machine diagram for how the sql_serializer transitions between each of these modes:

![](./doc/sync_state_machine.png)

The current mode of the serializer is controlled by a singleton object of class [indexation_state](./include/hive/plugins/sql_serializer/indexation_state.hpp).

Remark: enabling already enabled indexes or foreign keys does not take time because nothing is changing in the database.

### Massive sync index policy

Every insert has to maintain the indexes present on a table. An index whose leading key grows with the chain
(block number, block or operation id, block time) gets its entries appended at the right edge of the btree, so
maintaining it during a massive sync costs almost nothing. An index keyed by a value that is random with respect to
insert order (a transaction hash, an account, an operation type, a json body expression) touches a random leaf for
every row, and late in the chain that cost dominates the replay. On a mainnet clone at block 110M, inserting with all
indexes present cost 3.7-4.6 ms per block more than without any, against 0.06-0.12 ms with only the monotonic ones.

`hafd.indexes_constraints.massive_sync_class` records the class of each core index and PK/UNIQUE constraint; it is
assigned by `hive.default_massive_sync_index_class` the first time a row is saved and an operator may `UPDATE` it
afterwards (later massive syncs keep the new value). Rows of other tables, foreign keys and app-registered indexes
have no class (NULL); foreign keys are dropped during every massive sync.

| class | indexes | why |
|---|---|---|
| keep | `pk_hive_blocks`, `hive_blocks_created_at_idx` | block number, block time |
| keep | `hive_transactions_block_num_trx_in_block_idx` | block number |
| keep | `pk_hive_operations`, `hive_operations_block_num_id_idx`, `hive_operations_block_num_trx_in_block_idx`, `hive_operations_op_types_*_idx` (`hive.register_op_type_partial_index`) | operation id / block number; what the apps' block-range scans read |
| keep | `pk_hive_applied_hardforks`, `hive_applied_hardforks_block_num_idx` | a few dozen rows ever |
| keep | `pk_hive_accounts_id`, `uq_hive_accounst_name`, `hive_accounts_block_num_idx` | apps look accounts up by name and id on every batch, which without them is a sequential scan of millions of rows; the table gets one row per new account, so maintaining them costs a few leaf inserts |
| defer | `pk_hive_transactions`, `pk_hive_transactions_multisig` | transaction hash, the largest single cost |
| defer | `hive_blocks_producer_account_id_idx` | producer account |
| defer | `hive_operations_op_type_id_block_num`, custom_json and other partial or expression indexes apps created on `hafd.operations` | operation type, json body |
| defer | `hive_account_operations_uq1`, `hive_account_operations_account_id_op_type_id_idx` | account id |
| defer | any other index on these tables | unknown shape |

With `keep-monotonic`, `hive.disable_indexes_of_irreversible('keep-monotonic')` leaves the `keep` rows `created`, and
`hive.is_instance_ready_for_block_processing()` turns true as soon as all of them exist, while hived still replays and
`hive.end_massive_sync` moves the irreversible head batch by batch. `hive.is_instance_ready()` keeps meaning that every
core index exists. When the sync ends, `indexes_controler::enable_indexes` rebuilds the `defer` indexes as before while
the opted-in applications keep processing blocks. Locks they meet during the restore:

* `CREATE INDEX` takes a SHARE lock, which blocks only writers. PK/UNIQUE constraints are rebuilt the same way:
  `CREATE UNIQUE INDEX` and then `ALTER TABLE ... ADD CONSTRAINT ... USING INDEX`, which holds an ACCESS EXCLUSIVE lock
  only for the catalog change. That lock still waits for running readers of the table, and readers arriving meanwhile
  queue behind it, so a long application transaction reading `hafd.transactions` or `hafd.accounts` delays it and the
  readers behind it until it commits.
* `hafd.account_operations` is rebuilt with `CLUSTER`, which holds an ACCESS EXCLUSIVE lock on that table for its whole
  rebuild; applications must not read `hafd.account_operations` before `hive.wait_for_core_indexes` for it returns.
* restoring foreign keys takes SHARE ROW EXCLUSIVE locks, and the final `VACUUM (FREEZE, ANALYZE)` of
  `hafd.account_operations` a SHARE UPDATE EXCLUSIVE lock; neither blocks readers.

A massive sync resumed with `keep-monotonic` after one interrupted under `drop-all` does not rebuild the missing `keep`
indexes until the sync ends, so early block processing does not start in that run.

### Collect data from hived's chainbase
In each mode of the serializer, the block data that will be written to the HAF database is cached inside [cached_data_t](./include/hive/plugins/sql_serializer/cached_data.h). 

![](./doc/collecting_block_in_cache.png)

At the end of the ```sql_serializer_plugin_impl::on_post_apply_block``` method,  ```indexation_state::trigger_data_flush``` is called to determine if
the data cached so far should be dumped yet to the HAF database (the triggering condition depends on the serialization mode).

### Dumping cached block data to PostgreSQL database
There are two class which are responsible for dumping block data to the hive_fork_manager.
- [reindex_data_dumper](./include/hive/plugins/sql_serializer/reindex_data_dumper.h) is used to massively dump only irreversible blocks to the database directly to irreversible tables in hive_fork_manager. This dumper is optimized to dump a large number of blocks in a single batch operation. The different types of data in each batch of blocks is dumped using several threads with separate conections to the database. These writing threads do not wait for each other, so FOREIGN KEY constraint checks have to be disabled before operating with this dumper. Because its threads do not wait for each other, the content of the irreversible tables managed by the hive fork manager may be temporarily inconsistent. When all the threads of the current batch of blocks have completed, the rendevouz pattern is used to inform the database which block is known as the head of the fully dumped (consistent) blocks. It does so by calling the `end_massive_sync` function in hive_fork_manager.

**Note:** the `end_massive_sync` function name is somewhat misleading: it does NOT indicate that sql_serializer is leaving massive_sync mode, only that it has completed the serialization of the current batch of blocks being serialized. In the future, this function will probably be renamed to something like serialization_of_batch_completed. The sql_serializer indicates that it has actually exited massive sync mode when it calls the hive_fork_manager function that creates the indexes and foreign keys.
  
  ![](./doc/reindex_dumper.png)

- [livesync_data_dumper](./include/hive/plugins/sql_serializer/livesync_data_dumper.h)
is responsible for dumping one block at a time using the `hive.push_block` function (defined in `hive_fork_manager`).  
It supports both reversible and irreversible blocks. Each block is processed concurrently by multiple threads, which convert  
the block data into SQL-formatted `std::string`s. Once all threads havecompleted processing the block, a rendezvous object assembles the SQL  
query and passes it to the Write-Ahead Log (WAL)([write_ahead_log.h](./include/hive/plugins/sql_serializer/write_ahead_log.hpp)) for scheduling
the block insertion into the database. The WAL mechanism allows `hived` to immediately return to its main  
synchronization loop without waiting for database operations to complete. To ensure resilience against unexpected shutdowns, all scheduled blocks  
are first written to a WAL file, which is stored in a separate folder alongside the block log in the HAF data directory.
A dedicated WAL thread processes this file by pushing blocks to the database using `hive.push_block` and then removing the corresponding  
entries from the WAL file after successful insertion.




  ![](./doc/livesync_dumper.png)

The dumpers are triggered by the implementation of `indexation_state::flush_trigger`. This trigger makes the decision if cached data can be dumped or not. There are 3 implementation of this trigger:
- **reindex_flush_trigger**
  <p>All blocks in the cache are dumped when 1000 blocks have been added to the cache.
- **p2p_flush_trigger**
  <p>Blocks are dumped when at least 1000 blocks are in the cache, but only irreversible blocks in the cache are dumped.
- **live_flush_trigger**
  <p>Each block is dumped immediately after it is cached.

In each mode of indexation (serialization), there is a different combination of the flush_trigger and a dumper:
- **start** : no flush trigger nor dumper
- **p2** : p2p_flush_trigger + reindex_data_dumper
- **reindex** : reindex_flush_trigger + reindex_data_dumper
- **live** : live_flush_trigger + livesync_data_dumper
