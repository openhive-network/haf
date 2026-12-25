# HIVE_FORK_MANAGER
The fork manager is composed of SQL scripts to create a Postgres extension that provides an API that simplifies reverting app data when a fork switch occurs on the Hive blockchain.

## Installation
It is possible to install the fork manager in two forms - as a regular Postgres extension or as a simple set of tables and functions, but installation as an extension is recommended.

### Install fork manager as a postgres extension
1. Create a `build` directory somewhere and make it the current working directory.
2. `cmake <path to root of the project psql_tools>`
3. `make extension.hive_fork_manager`
4. `make install`

To start using the extension in a new database, create a database and execute the psql command to install the extension:
1. `createdb -O hive my_db_name`
2. `psql -d my_db_name -c "CREATE EXTENSION hive_fork_manager CASCADE;"`
The CASCADE option is needed to automatically install extensions that the hive_fork_manager depends on.


### Alternatively, you can manually execute the SQL scripts to directly install the fork manager
The required ordering of the sql scripts is included in the cmake file [src/hive_fork_manager/CMakeLists.txt](./CMakeLists.txt).
Execute each script one-by-one with `psql` as in this example: `psql -d my_db_name -a -f  context_rewind/data_schema.sql`

## Architecture
All elements of the fork manager are organized into two schemas: **`hive`** and **`hafd`**.
- **Schema `hafd`** contains data types and data collected by the Hive Application Framework (HAF). These objects are critical to the system and **cannot be modified or dropped** during the HAF update process. This is because there is no efficient or safe method to alter the data that has already been collected in the tables.
- **Schema `hive`**, on the other hand, contains types and run-time code definitions, such as functions, procedures, and views. These objects **can be freely modified or removed** during updates, as they are not tied to persistent data but are responsible for executing run-time logic.
- **Schema `hive_update`**, contains only functions which are used during updating HAF.

As part of the update operation, **the `hive` schema and all its objects are dropped at the beginning** of the update process to ensure a clean environment for the new definitions.

 

The fork manager is written using an "events source" architecture style. This means that during live sync, hived only schedules new events (by writing block data to the database), and then HAF apps process them at their own pace (by using fork manager API queries to get alerted whenever hived has modified the block data).

The fork manager is designed to work with [transaction isolation level](https://www.postgresql.org/docs/10/transaction-iso.html) `READ COMMITTED`, which is the default for PostgreSQL.

The fork manager enables multiple Hive apps to use a single block database and process blocks completely independently of each other (apps do not need to place locks on the shared blockchain data tables).

Hive block data is stored in two separated, but similar tables: irreversible and reversible blocks. Whenever a block becomes irreversible, hived uses the hive_fork_manager api to signal that the associated data should be moved from the reversible tables to the irreversible tables.

A HAF app groups its tables into a named "context". A context name can only be composed of alphanumerical characters and underscores. An app's context holds information about its processed events, blocks, and the fork which is now being processed by the app. These pieces of information
are enough to automatically create views which combine irreversible and reversible block data seamlessly for queries by the app. The auto-constructed view names use the following template: '{context_schema}.{blocks|transactions|multi_signatures|operations}_view'.

### Joining a context's views: where to put the block range
PostgreSQL does not carry a predicate across a join's equality: with `JOIN app.blocks_view bv ON bv.num = ov.block_num`, a `WHERE bv.num BETWEEN ...` restricts only `blocks_view`, never the operations view. Which view carries the block range therefore decides the plan:
- Always put the block-range predicate on the operations side of the join: `block_num` of `operations_view` or `operations_view_extended`. For a join over a range of blocks, put the range on each joined view.
- :warning: `operations_view_extended` of a forking context joins the block of each operation inside the view, so a join cannot probe it by index from `blocks_view`. **A range on `blocks_view` alone scans every operation**: on a mainnet database such a join takes over 30 s for 11 blocks. With the range on the operations side, or on both views, it takes about 1 ms per block (~150 ms for 10k blocks).
- `operations_view` joined to `blocks_view` over a range is fastest with the range on both views: 85 ms for 10k blocks, against 350 ms with the range on `operations_view` only.

For a context with the schema `app`:
```sql
-- a single block
SELECT ov.id, ov.op_type_id, ov.body, bv.created_at
FROM app.operations_view_extended ov
JOIN app.blocks_view bv ON bv.num = ov.block_num
WHERE ov.block_num = 5000;

-- a range of blocks: the range on each joined view
SELECT ov.id, ov.op_type_id, ov.body, bv.created_at
FROM app.operations_view_extended ov
JOIN app.blocks_view bv ON bv.num = ov.block_num
WHERE ov.block_num BETWEEN 4996 AND 5005
  AND bv.num BETWEEN 4996 AND 5005;
```
The same applies to `operations_view` in place of `operations_view_extended`.

This warning is not repeated in the `COMMENT ON VIEW` of `operations_view_extended`. That comment is the shape marker returned by `hive.context_view_shape`, which the extension update compares with each context view's comment to find views of an outdated shape and recreate them. Any change to the comment's text is therefore a change of the marker, and recreates the view in every existing context at the next update.

### Overview of the fork manager and its interactions with hived and HAF apps
![alt text](./doc/evq_c3.png )

### Hived block-processing algorithm
![alt text](./doc/evq_hived_process_blocks.png)


### Requirements for an HAF app algorithm using the fork manager API
Only roles ( users ) which inherits from 'hive_applications_group' have access to 'The App API', and only these roles allow apps to work with 'hive_fork_manager'

Any HAF app must first create a context, then create its tables which inherit from `hive.<context_name>`. The context is owned and can be accessed only by the role which created it.

#### Recommended synchronization loop algorithm for applications
It turned out that most applications (if not all) have synchronization divided into stages relative
to the distance between the Hive head block and the application's last synchronized blocks.
Usually, at different stages, some indexes are dropped or created, which impacts synchronization performance.
Based on this observation, a simple algorithm for block synchronization is proposed.
In this algorithm, the context defines stages with a name, distance to the head block when they 
will be enabled, and the number of blocks to process in one turn.
There is no need to have knowledge about the fork manager's implementation details to correctly 
determine the range of blocks to synchronize, commit, and stop the application.

![alt text](./doc/evq_new_app_process_block.png)

1. The author of the application needs to divide synchronization into stages. Stages are defined here: [src/application_loop/stages.sql]
   There is a special stage LIVE, which is always chosen when application is working near to head block or on reversible blocks.
   There is also another special stage 'wait_for_haf' which is automatically set on an application when it waits for HAF entering to live blocks synchronization.
   In 'wait_for_haf' stage applications cannot process blocks because they won't get ranges of blocks for processing.
2. During the creation of a context, an array of stages needs to be passed to 'hive.app_create_context'. The array must contain LIVE stage, which is returned by 'hive.live_stage' function.
3. The procedure 'hive.app_next_iteration' will return the range of blocks to synchronize (as the out parameter _blocks_range) or NULL if there are no new blocks.
4. The name of the current stage of a context can be obtained with 'hive.get_current_stage_name'.
5. At the beginning of 'hive.app_next_iteration', a transaction commit is issued.
6. If the application needs to be stopped, then stop processing immediately after calling 'hive.app_next_iteration'.

#### Application registry: dependencies, pausing and block-processing drivers
An application is a group of contexts moved together by one loop. Registering it lets the
fork manager coordinate applications with each other (issue #341):

```sql
SELECT hive.app_register( 'hivesense', ARRAY[ 'hivesense_app' ], _process_procedure => 'hivesense_app.process_blocks' );
SELECT hive.app_add_dependency( 'hivesense', 'hivemind' );
```

* `hive.app_register( _name, _contexts, _process_procedure, _completed_block_function )` registers (or re-registers, which is
  safe to run from install scripts) an application owned by the caller. Applications may detect the
  registry with `to_regprocedure( 'hive.app_register(text, hive.contexts_group, text, text)' )`: this
  signature is kept as it is, and further properties are set by separate functions. Contexts may belong to a
  single application. An application whose contexts are all already part of another application
  (one embedded in it, like the balance tracker in haf_block_explorer, whose loop drives both) is
  not registered: the call is a no-op, so the embedded application's install script can be re-run
  on an installed database. `_process_procedure` names a procedure taking `( hive.blocks_range )` that a
  generic block-processing driver calls with every delivered range; leave it NULL for applications
  that drive their own loop (e.g. with several connections).
* `hive.app_add_dependency( _name, _depends_on )` / `hive.app_remove_dependency` declare that
  `_name` must never process a block before `_depends_on` has processed *and committed* it.
  Dependencies form a DAG (cycles are rejected). `hive.app_next_iteration` and `hive.app_next_block`
  enforce this by capping every delivered range at the lowest `current_block_num` among the
  dependencies' contexts (`hive.app_dependencies_block_limit`); a dependent application simply gets
  NULL (nothing to do) until its dependency catches up. Since `current_block_num` is committed
  together with the application's work for that block, the dependency's tables are complete up to
  every block the dependent sees. Processing order and parallelism follow from this alone:
  independent applications run concurrently, dependent ones trail their dependencies by at most
  one iteration, and nobody has to sequence them.
* An application whose loop does not commit its position together with its data (hivemind's
  massive sync commits `current_block_num` before the batch, as a crash-recovery marker) passes
  `_completed_block_function => '<schema>.<function>'` to `hive.app_register`: an INT function
  returning the highest block whose data it has committed, used by the gating instead of its
  contexts' `current_block_num`.
* An application must register under the name of its block-processor lock (the name it passes to
  `hive.acquire_app_block_processor_locks` and `hive.try_acquire_app_install_lock`): the lock
  helpers find its registration by that name to tell whether its installation is broken. It is
  broken when its `_process_procedure` or `_completed_block_function` no longer exists, or when its
  `_health_function` reports a reason or fails. A block-processor then refuses to take the lock,
  and an installer does not skip its work while the lock is held: it waits about 10 s for the
  holders to go, then fails naming them. An installer whose lock is held while no application is
  registered under its name (the application is not installed, e.g. after a partial uninstall)
  waits the same and then proceeds, since the holders cannot be doing useful work on it.
  Installers of the same application are serialized by a separate per-app installer lock that
  block-processors never take: `hive.try_acquire_app_install_lock` takes it first and keeps it for
  the session, like the application's lock, so an installer proceeding without the application's
  lock still keeps others out. A second installer finding it held returns FALSE at once, with a
  NOTICE naming the installer that holds it.
* `hive.app_register_lock_only( _name )` registers (or re-registers, keeping the paused flag and
  clearing the health function) a *lock-only* application owned by the caller: one without
  contexts, process procedure or completed block function, such as HAfAH, an API layer over HAF
  tables with no block processor. It gives the application a registration under its lock name, so
  its installer takes part in the install lock like any registered application's: it skips while
  the lock is held by a healthy application, instead of installing without the lock after waiting,
  and waits then fails while the application's health function (set with
  `hive.app_set_health_function`) reports it broken. Do not register such an application with a
  context that never advances instead: an attached context left behind holds back HAF-wide work
  such as the reversible data cleanup. Nothing may depend on it (`hive.app_add_dependency`
  refuses), no block-processing driver can run it, and it refuses a name already registered with
  contexts. `hive.app_register` still requires at least one context.
  ```sql
  SELECT hive.app_register_lock_only( 'hafah' );
  SELECT hive.try_acquire_app_install_lock( 'hafah' );
  ```
* `hive.app_set_health_function( _name, _health_function )` sets (NULL clears) the application's
  health function, after `hive.app_register`, which clears it on re-registration. It requires the
  same authority as re-registering the application. `_health_function => '<schema>.<function>'`
  names a function taking no arguments and returning
  TEXT: NULL while the installation is healthy, otherwise the reason it is broken, which the lock
  helpers' errors quote. Use it when the procedures above do not tell, e.g. for an application
  that registers neither. It runs on every lock acquisition, so keep it cheap and read-only, and
  make it `SECURITY DEFINER` so that a dependent's block-processor can run it without access to the
  application's tables (it still needs `USAGE` on its schema and `EXECUTE` on it; a caller lacking
  either treats the application as healthy). `hive.app_set_health_function` refuses a function that
  does not exist.
* `hive.app_pause( _name )` / `hive.app_resume( _name )` stop and restart block delivery for an
  application without stopping its process: while paused, `hive.app_next_iteration` returns NULL.
  `haf_maintainer` may pause or resume any application; owners may pause their own.
* `hive.app_unregister( _name )` removes the registration (removing an application's last context
  does this implicitly). Applications that depended on it lose that gate, which is logged as a warning.

`hive.app_next_iteration( ..., _wait => FALSE )` returns NULL immediately when there is nothing to
process instead of waiting inside the database. This is the entry point for *block-processing
drivers*: a client that runs `LISTEN haf_new_block; LISTEN haf_new_irreversible;` once, then loops
`CALL hive.app_next_iteration( ..., _wait => FALSE )` → `CALL <process_procedure>( range )` while
ranges arrive, and otherwise idles on its connection until a notification (or a short timeout, e.g.
1 s, since dependency progress does not notify) wakes it. An idle client consumes its notifications
(which a session stuck in an eternal `CALL main()` never can), the backend shows as idle in
`pg_stat_activity`, and no transaction is ever held open across a wait. `hive.push_block` notifies
`haf_new_block`, `hive.set_irreversible` notifies `haf_new_irreversible`. The default
`_wait => TRUE` keeps the classic eternal `CALL main()` loops working unchanged; such a loop commits
the iteration before it waits, so a waiting application holds no lock on `hafd.contexts`.
`hive.app_next_iteration` gets its blocks from the 3-argument `hive.app_next_block`, so a setup that
wraps that function (e.g. hivemind's CI mocks, which cap the ranges to sync a live tail) shapes the
ranges the loop hands out.
Each transaction of `hive.app_next_iteration` (and `hive.app_next_block`) that touches `hafd.contexts`
holds the advisory key `hive.contexts_compaction_gate_key()` shared until it ends. While live,
hived takes it exclusively to rewrite `hafd.contexts` with `VACUUM FULL` once the table outgrows
`psql-contexts-compaction-threshold`, so an iteration's transaction that stays open (e.g. a driver's
own `BEGIN ... COMMIT` around a long range) delays that compaction, and new iterations wait for a
compaction in progress. hived never queues for the key, so an iteration that stays open never makes
the other applications' iterations wait.
A driver that owns the transaction (`BEGIN; CALL hive.app_next_iteration(...); CALL <process_procedure>(range);
COMMIT`) must also call `hive.app_perform_maintenance( _contexts )` after committing: it performs the
periodic shadow-table vacuum that `hive.app_next_iteration` can only do itself when it controls the
transaction. A reference driver, `haf_app_driver.py`, ships with the `psql` client image.

The registry lives in `hafd.applications` and `hafd.application_dependencies`.

#### Old still supported, most flexible but complicated algorithm
For the sake of compliance with applications that used the old fork manager version, the old method of
block synchronization is still supported. It is a complicated algorithm in which the application 
author needs to understand concepts such as massive sync, details of context attachments, the current
block state, and when to issue a commit. While this method has proven to be prone to bugs,
it offers more flexibility to applications without requiring predefined stages.

![alt text](./doc/evq_app_process_block.png)

A HAF app calls `hive.app_next_block` to get the next block number to process. If NULL was returned, the app must immediatly call `hive.app_next_block` again. Note: the app will automatically be blocked when it calls `hive.app_next_block` if there are no blocks to process. 

When a range of block numbers is returned by app_next_block, the app may edit its own tables and use the appropriate snapshot of the blocks
data by querying the '{context_schema}.{ blocks | transactions | operations | transactions_multisig }' views. These view present a data snapshot for the first block in the returned block range. If the number of blocks in the returned range is large, then it may be more efficient for the app to do a "massive sync" instead of syncing block-by-block.

To perform a massive sync, an app should detach the context, execute its sync algorithm using the block data, then reattach the context. This will eliminate the performance overhead associated with the triggers installed by the fork manager that monitor changes to the app's tables.

It is possible that an app's operation will be stopped for some reason during a massive sync (i.e. when its context is detached). To deal with this potential scenario, when an app is restarted it should check if its context is attached using `hive.app_context_is_attached`, and if not then it needs to attach again using `hive.app_context_attach` and then 'COMMIT' a pending transaction.

To attach the context, the app has to know the block number of the last processed block. An app in massive sync (detached context mode) should call `app_set_current_block_num` after processing a batch of blocks (just before commiting the new app state) to periodically update the current block number to allow proper context re-attachment. Note: this function should only be called during massive sync and to prevent it from being called during normal sync it will throw an exception if called with an attached context.

#### Note: an app's commit timing is important to preserve app consistentcy after an interruption
In order to make sure apps maintain a consistent state when interrupted and restarted, commits should be done
after changing all state associated with processing a block (or a batch of blocks during massive sync). 

The current_block_number is automatically incremented by app_get_next_block when a context is attached,
so DO NOT call commit after making this call until the app has finished processing the block 
(otherwise, if the app is interrupted during normal sync, it will think it has finished processing an unfinished block).

Similarly, when an app is operating with a detached context (in massive sync), do not make a commit call until
all blocks in a batch are fully processed AND the current_block_number has been updated using hive.app_set_current_block_num.

#### Using a group of contexts
In certain situations, it becomes necessary to ensure that multiple contexts are synchronized
and point to the same block. This synchronization of contexts allows for consistent behavior
across different applications. To achieve this, there are specific functions/procedures available, such as 'hive.app_next_iteration',
that operate on an array of contexts and move them synchronously.

When using synchronized contexts, it is of utmost importance to ensure that all the contexts within a group
are consistently in the same state. This means that the contexts shall always traverse blocks together within 
the same group of contexts passed to the functions.

#### Managing Indexes

Indexes in **HAF** are managed by **`hived`**, ensuring consistency, security, and optimal
query performance. The **Index Management API** is designed to manage indexes on **HAF-managed
tables** only. Applications must not create indexes manually on these tables. However, for
application-specific private tables, applications retain full control over index creation and
management.

##### - Registering an Index Dependency

Applications should use the function **`hive.register_index_dependency`** to declare an index
they require on **HAF-managed tables**. This function:
- Parses the **`CREATE INDEX`** command.
- Associates the index with a **specific application context**.
- Ensures that indexes are only created by **`hived`**, preventing direct modifications by
  applications.

##### Example Usage:
```sql
SELECT hive.register_index_dependency(
    'my_app_context',
    'CREATE INDEX my_index ON my_schema.my_table (column_name);'
);
```
This request is stored in **`hafd.indexes_constraints`**, and `hived` will later process and
create the required indexes.

**Register an index on a HAF table at application install or start, before HAF leaves massive sync.**
When the registration is made in time, `hived` builds the index non-concurrently when it enters LIVE
sync, as part of the restore of that table's indexes (`hive.proc_restore_indexes`), together with HAF's
own indexes. That restore commits after each index it builds, so it holds back vacuum only for the
build that is running. An index registered later is built by `hived` while LIVE with `CREATE INDEX CONCURRENTLY`.
Such a build holds back vacuum for the whole database while it scans the table, which for
`hafd.operations` can take hours, and it waits for every transaction older than itself before it
finishes.

`hived` does not start such a concurrent build while any context, attached or detached, is finalizing its sync:
- the application flagged the context with **`hive.app_set_finalizing`**, or
- the context's stage is a massive-sync one (any stage but `live` and `wait_for_haf`) while it is at
  most `psql-index-build-finalizing-distance` blocks (default 1000) behind the irreversible head.

An index waits at most `psql-index-build-max-deferral` seconds (default 6 hours) from its
registration; after that it is built anyway. A build already running is never cancelled. While
builds are deferred, `hived` logs the deferred indexes and the contexts that defer them.
`hive.missing_index_builds` shows the indexes waiting to be built and what defers each of them.

##### Example Usage:
```sql
-- before the application's own finalization (building its indexes, a long final transaction)
SELECT hive.app_set_finalizing( ARRAY[ 'my_app_context' ] );
-- ...
SELECT hive.app_set_finalizing( ARRAY[ 'my_app_context' ], FALSE );
```

##### - Indexing custom_json operations by type

An application that reads `custom_json` operations of a few types requests a partial index on
`hafd.operations` for them with **`hive.register_custom_json_type_index`**:
```sql
SELECT hive.register_custom_json_type_index('my_app_context', ARRAY['follow', 'reblog']);
```
- The index is keyed on block number and limited to the requested types
  (`ON hafd.operations (hafd.operation_id_to_block_num(id)) WHERE custom_json_type_id IN (...)`),
  so it serves block-range scans of these types and whole-chain lookups of them.
- It is registered with `hive.register_index_dependency`, so `hived` builds it concurrently.
- It is registered only when every requested type has an id in `hafd.custom_json_types`, i.e.
  `hived` has met it in a block. A request made earlier is kept, and the index is registered
  when the last of its types appears.
- Requesting the same set again (e.g. at every application start) changes nothing.
- A context has one such request. When it requests another set, its index for the previous set
  is released once the index for the new set is created.
- `hived` never waits on it. When the last type appears while the requesting transaction is still
  open, the index is registered at the context's next `hive.app_next_iteration` / `hive.app_next_block`.

The planner uses a partial index only when the query's `custom_json_type_id` condition is provable
at plan time: write the ids as literals (`custom_json_type_id IN (2, 5)`), not as a function call
or a parameter of a generic plan.

`hive.create_custom_json_type_index` is deprecated and will be removed: it builds its index with a
plain `CREATE INDEX`, which blocks `hived`'s writes to `hafd.operations`, and raises a `WARNING`.

##### - Indexing operations by type

An application that reads only a few operation types requests a partial index on
`hafd.operations` for them with **`hive.register_op_type_partial_index`**:
```sql
SELECT hive.register_op_type_partial_index('my_app_context', ARRAY[17, 61, 72]::SMALLINT[]);
```
- The index, `hive_operations_op_types_<ids>_idx`, is keyed on block number and limited to the
  requested types (`ON hafd.operations (hafd.operation_id_to_block_num(id)) WHERE op_type_id IN (...)`).
- It is registered with `hive.register_index_dependency`, so `hived` never waits on its build:
  requested before HAF leaves the massive sync (e.g. at install), it is built when HAF enters LIVE;
  requested later, `hived` builds it concurrently.
- A massive sync keeps it, like the core block-number indexes.
- Contexts requesting the same types share one index; it is dropped when no context needs it.
  An index that already exists under its name is registered as created, not rebuilt.

`hive.create_op_type_partial_index(ids)` is deprecated and will be removed. It raises a `WARNING`
and requests the same index without a context, so `hived` builds it later instead of the caller;
it no longer builds the index with a plain `CREATE INDEX`, which blocked `hived`'s writes.

##### - Checking Index Creation Status

Applications can check if `hived` has finished creating the registered indexes using
**`hive.check_if_registered_indexes_created`**.

##### Example Usage:
```sql
SELECT hive.check_if_registered_indexes_created('my_app_context');
```
- Returns `TRUE` if all indexes registered under the given application context are created.

##### - Flagging a context as finalizing

**`hive.app_set_finalizing( _contexts, _finalizing => TRUE )`** stores the flag in `hafd.contexts.is_finalizing`.
While it is set on a context, attached or detached, `hived` defers the concurrent builds of registered indexes
(see *Registering an Index Dependency*). Set it before the application's own finalization and clear it
with `_finalizing => FALSE` afterwards; a flag left set defers a build only up to `psql-index-build-max-deferral`.
- Returns `FALSE` if any index is still missing.

##### - Removing Index Dependencies

When an application no longer needs its registered indexes, it should call
**`hive.app_remove_index_dependencies`** to clean up the dependency records (`hive.app_remove_context`
does this automatically). It is callable by the context's owner (or a role that can impersonate it);
`hive.remove_index_dependencies` does the same without the ownership check but requires write access
to `hafd.indexes_constraints`. However, indexes
are **not removed if other application contexts depend on them**. The system ensures that
indexes remain available until all dependent applications have deregistered their use.

##### Example Usage:
```sql
SELECT hive.app_remove_index_dependencies('my_app_context');
```
- This removes the application context from the index dependency list.
- If no other application contexts rely on the index, the index will be **dropped**.

##### - Index Creation Timing Considerations

The timing of index creation significantly impacts performance and system efficiency.
Applications should consider:

- **Before Synchronization:** Registering index dependencies prior to synchronization allows
  `hived` to incorporate these indexes during its initial setup. This ensures that indexes
  are built non-concurrently alongside other HAF indexes, leading to a streamlined process.

- **After Synchronization:** If indexes are registered post-synchronization, `hived` will create
  them concurrently to avoid disrupting operations. This may result in longer index creation
  times and increased resource usage.

**Recommendation:**
To optimize performance, applications should register their required indexes **before**
initiating synchronization. This approach ensures that index creation is integrated into the
synchronization process, improving efficiency and reducing system load.

##### - Processing blocks while hived replays

By default `hive.app_next_iteration` and `hive.app_next_block` deliver blocks only when `hive.is_instance_ready()`
holds, i.e. after hived has rebuilt every index it dropped for a massive sync. When hived runs with
`psql-massive-index-policy = keep-monotonic` (see the sql_serializer README), it keeps the indexes keyed by block
number or operation id and the `hafd.accounts` indexes (lookups by account name or id) during the sync, and an application whose block processing reads only block ranges through
the views can start processing irreversible blocks while hived is still replaying:

- `hive.app_context_set_early_block_processing( _contexts, _enabled => TRUE )` opts the contexts in. A group of
  contexts processes blocks early only when all of them opted in. The setting is stored in `hafd.contexts.early_block_processing`.
- `hive.is_instance_ready_for_block_processing()` / `hive.wait_for_ready_instance_for_block_processing( _contexts, _timeout, _wait_time )`
  report or wait for that state; `hive.is_instance_ready()` / `hive.wait_for_ready_instance()` keep meaning that all
  core indexes exist.
- The indexes deferred to the end of the sync (`hive_account_operations_uq1`, `pk_hive_transactions` and the others
  with `massive_sync_class = 'defer'` in `hafd.indexes_constraints`) may be missing. Before a step that needs one,
  call `hive.wait_for_core_indexes( _contexts, 'hafd.account_operations', 'hive_account_operations_uq1', _timeout )`
  (or pass `_index_name => NULL` to wait for all core indexes of the table); `hive.are_core_indexes_created()` checks
  the same without waiting.
- While the instance is not ready, `hive.app_next_iteration` keeps such contexts detached, also once they catch up
  with the blocks hived has dumped: there are no reversible blocks yet. It attaches them when `hive.is_instance_ready()`
  holds. `hive.app_next_block` delivers irreversible blocks to detached contexts through the non-forking path, as
  with pruning; every range ends at or below `hafd.hive_state.consistent_block`.

Without the option on the node the opt-in has almost no effect: during a `drop-all` massive sync the `keep` indexes
are dropped too, so opted-in contexts start only during the final index rebuild, once those are back.

##### - Ordering of `hafd.account_operations` after a massive sync

When `hived` rebuilds `hive_account_operations_uq1` after a massive sync, it first puts the rows of
`hafd.account_operations` in `(account_id, account_op_seq_no)` order, so an account's history is read
from few pages. `hive.proc_reorder_account_operations` does it in steps that commit on their own: it
copies the heap a slice at a time into unlogged tables, one per range of accounts, sorts each range,
and then, in one transaction, truncates `hafd.account_operations` and appends the sorted ranges to it, or,
when the table is partitioned (see below), attaches them as its partitions.
The table keeps its OID, so its views, grants and row type are untouched. Only that last copy holds
back vacuum for the whole database for its full length. It also holds an `ACCESS EXCLUSIVE` lock on
the table, so reads of the table wait for it. Before the copy the table can be read as usual. The
reorder needs free disk space of about twice the table's size.

The setting `hive.account_operations_copyback` selects how that last copy writes the rows: `insert`
(`INSERT ... SELECT`, the default when it is unset) or `copy`, which `hived` sets for its session unless it
is set for the database or role. With `copy`, `hive.proc_restore_indexes` returns once the heap is copied
into the ranges, and `hived` sorts them (`hive.proc_do_account_operations_reorder_steps('sort')`, with the
helpers) while it copies them back itself, in one transaction: `hive.start_account_operations_copyback()`
checks that the table has no index and truncates it, `hived` streams each range, in account order, as soon
as it is sorted (`hive.is_account_operations_range_sorted`), from a second connection into
`COPY hafd.account_operations FROM STDIN (FORMAT binary, FREEZE)`, and
`hive.end_account_operations_copyback(rows)` checks the row count and drops the ranges. The copy-back of the
first ranges so overlaps the sort of the later ones; its transaction, and its lock on the table, last from
the end of the copying of the heap to the end of the copy-back. `hived` then calls
`hive.proc_restore_indexes` again, which builds the indexes without reordering the table again. `COPY` inserts
the rows in batches and writes them frozen, with the visibility map set, so the `VACUUM (FREEZE, ANALYZE)`
that follows the restore skips them. `COPY ... FREEZE` has to be a statement of its own in the transaction that
truncated the table, which a PL/pgSQL procedure cannot run, hence the copy-back in `hived`. Set `insert` to go
back to the copy-back inside the procedure, e.g.
`ALTER DATABASE haf_block_log SET hive.account_operations_copyback = 'insert';`.

The copying of the slices and the sorting of the ranges are independent steps, listed in the unlogged
table `hafd.account_operations_reorder_steps`. `hived` runs helper connections alongside the restore
(`hive.proc_help_restore_indexes`), which claim those steps (`FOR UPDATE SKIP LOCKED`) and do them at the
same time as the restore's own connection; the ranges are sorted once every slice is copied. After the
final copy and `hive_account_operations_uq1`, the helpers build the table's other indexes, each on its own
connection. A table's PK/UNIQUE constraints are built one at a time, before its plain indexes, because
attaching a constraint's index takes an `ACCESS EXCLUSIVE` lock that would otherwise wait for the other
builds. A helper that fails loses nothing: the restore does what the helper did not commit. The parallel
sorts can leave a few ranges' sort files on disk at once, which stays well under the final copy's need.

The number of helpers per table comes from `hive.index_restore_helpers(table, cores)`, where cores is
the number of hardware threads `hived` sees. By default `hafd.account_operations`, whose restore is the
longest, gets one helper for every 4 threads beyond the first 4, at most 15 (7 on 32 threads, 3 on 16, 1
on 8), because each connection stages a range on one core. `hafd.operations`, whose builds would outlast the
reorder one at a time, gets one for every 8 threads beyond the first 8, at most 3, and at most
`max_parallel_workers / max_parallel_maintenance_workers - 2`, so that its builds leave one build's parallel
workers to the other tables (2 on 32 threads with 16 workers, 4 per build). The other tables get none, because
their index builds already run alongside each other. A table's plain indexes are built in
`hive.index_restore_order(table, command)`, longest first by estimate (`hive.index_restore_rank`): those of every
row whose key is random with respect to the insert order (`hive_operations_op_type_id_block_num`), which sort and
write every row and so slow the most when they run late beside the others, then those that read the operation
body, then those of every row in block order, then the partial ones. Within each, a group of indexes named after one of them
(`hive.index_restore_group`, e.g. `hive_operations_comment_search_permlink` with its `..._author` and
`..._parent_author`) is built one index after another, so that the sessions build them at once and share their
scans of the table (`synchronize_seqscans`): the group of the most estimated work first, and in it the index of
the most. Every partial index that does not read the operation body, such as those of
`hive.register_op_type_partial_index` and `hive.register_custom_json_type_index`, is in one group, `partial`,
whatever its name: such a build sorts few rows and is bound by its scan of the table, which the group's builds
share. On a full-size `hafd.operations` (steem-19, 2026-12-06), three of them took 470 s at once against
1,334 s one after another (2.84x). The indexes that read the operation body gained nothing from it (the three
`comment_search_permlink*` indexes took 76-85 min each at once, as one after another), so their groups stay by
name. The estimate (`hive.index_restore_cost`) is the operation types the predicate lists times the
references to the operation body, read from the command as stored, in any case. The restore logs the order it
chose with each index's class, group and costs (`Index build order of ...`), and every session,
the restore's and each helper's, logs the start and the end of each build it runs, tagged with the session
(`Index restore of hafd.operations (helper 2): ...`). While the restore runs, `hived` samples the table's builds
every 5 seconds on a connection of its own (`hive.index_build_samples`, from `pg_stat_progress_create_index` and
`pg_stat_activity`), and logs a line for each build once it ends, tagged with the session that ran it: the most
parallel workers it ran with, the heap blocks its scan covered and scanned, and the share of its leader's and
workers' samples spent waiting for I/O, e.g. `Index restore of hafd.operations (helper 2): build of
hive_operations_op_type_id_block_num on hafd.operations: 4 parallel workers launched (most sampled), ...`. A build
shorter than the interval is not sampled. The setting
`hive.index_restore_helpers`, e.g. `ALTER DATABASE haf_block_log SET hive.index_restore_helpers = '2';`,
sets the number for every table, and `'0'` turns helpers off. Each index build can also use PostgreSQL's
parallel maintenance workers (`max_parallel_maintenance_workers`), set for the database or role in the
same way.

The builds of `hafd.operations` are bound by reads of its heap. With PostgreSQL 18's asynchronous I/O
(`io_method = worker`, the default) those reads go through `io_workers` processes, 3 by default; for the replay
set `io_workers = 12` in `postgresql.conf` (it is reloaded without a restart), which made a single scan of the
table 13% faster. Set it back afterwards if the host's live load needs the processes elsewhere.

The reorder of `hafd.account_operations` and the build of `hive_account_operations_uq1` after it are the
longest chain of the restore, and index builds of other tables beside it slow it down. While it runs
(`hive.is_account_operations_reorder_running()`), each other table builds at most
`hive.index_builds_beside_account_operations_reorder` indexes at once, across its restore and its helpers: by
default 3 for `hafd.operations`, whose builds one at a time took longer than the reorder and so bounded the
restore, and 1 for the other tables. Set, it applies to every table; `'0'` holds the builds back until
`hive_account_operations_uq1` is built. The helpers read it too,
so set it for the database or role, e.g.
`ALTER DATABASE haf_block_log SET hive.index_builds_beside_account_operations_reorder = '2';`. `hived`
starts the other tables' restores once the restore of `hafd.account_operations` has taken its lock.
Once every range is sorted and until the copy-back commits (`hive.is_account_operations_copyback_running()`),
the reorder's connections are idle while the copy-back streams the ranges back in one connection. Then each
other table starts at most one build on those slots, `hafd.operations` too (none with `'0'`), and may also build up to `hive.index_builds_beside_account_operations_copyback` partial indexes at
once beside the builds the cap allows, 0 by default. The copy-back is one stream that bounds the restore, and
builds beside it compete for its disks: two partial builds beside it made it a fifth slower, so set it, for
the database or role, only where the disks have room to spare.

Applications read the same disks. `hive.is_index_phase_heavy()` is true while `hived` restores the indexes of
`hafd.operations` or `hafd.account_operations`; an application may poll it to put off its own heavy work, such as
its index builds and vacuums. The setting `hive.index_phase_app_holdback`, unset by default, holds back a group of
contexts that processes blocks early (`hive.app_context_set_early_block_processing`) while that is true and the
group is more than the setting's number of blocks behind HAF's irreversible head (`0` holds back every such group):
`hive.app_next_iteration` and `hive.app_next_block` wait as for an instance that is not ready. The applications'
sessions read it, so set it for the database or role, e.g.
`ALTER DATABASE haf_block_log SET hive.index_phase_app_holdback = '100000';`, once the logged builds show that
the applications' reads slow them down.

Before it starts, `hive.account_operations_reorder_space_suffices()` compares that need, twice
`pg_relation_size('hafd.account_operations')` plus a margin, with the setting
`hive.account_operations_reorder_free_space`. `hived` sets it for its session from `statvfs` on the
directory of the tablespace that holds the table (`pg_tablespace_location`, or `data_directory`). When the
space is short, the function logs a WARNING with both figures, and the restore reorders the table by
`CLUSTER` for this run, as with `hive.account_operations_reorder = 'cluster'`, without creating any
`hafd.account_operations_reorder_*` table. `CLUSTER` needs less free space: the new heap and its sort.
That need is not checked. When `hived` cannot see the directory, e.g. when PostgreSQL runs on another host
or in another container, it logs that and the space is not checked. A value an operator sets for the
database, e.g. `ALTER DATABASE haf_block_log SET hive.account_operations_reorder_free_space = '500GB';`,
is used as it is, and `hived` does not measure.

The margin is a tenth of the table's size by default. It leaves room for the temp files of the other
tables' index builds, which run at the same time. Those temp files can be much larger than the margin,
e.g. 1.78 TB on mainnet. Change it with `hive.account_operations_reorder_space_margin`, a size such as
`'500GB'`. On a compressing filesystem, such as ZFS, the logical size of the table overstates the need.
There a negative margin, e.g. `'-200GB'`, lowers the requirement.

The setting `hive.account_operations_reorder` selects the method: `rewrite` (the default) or `cluster`,
which builds the index first and runs `CLUSTER` on it. That is one statement which holds back vacuum
for its whole length, about 2 hours on mainnet. Set it where `hived`'s connections see it, e.g.
`ALTER DATABASE haf_block_log SET hive.account_operations_reorder = 'cluster';`.

##### - Partitioning of `hafd.account_operations`

In a database created since this version, `hafd.account_operations` is partitioned by ranges of
`account_id`, so that the reorder above ends without a copy-back: in one transaction,
`hive.attach_account_operations_ranges()` drops the table's partitions, empties its default partition and
attaches the sorted ranges as its partitions instead (`account_operations_p<range>`), from each range's lower
to its upper bound, with `MINVALUE` and `MAXVALUE` at the ends. Each attach is a catalog change: every range is
written into a table that has a `CHECK` constraint of its bounds from the start
(`hive.create_account_operations_range_table`), which implies the partition's bounds, and the table has no
index or foreign key then. `ATTACH PARTITION` checks a foreign key by scanning the partition even when it is
`NOT VALID`, so the attach refuses to run with one, and `hive.proc_restore_indexes` reorders a table that has
one by `CLUSTER` of each partition instead. The table keeps its OID, so its views, grants and row type are
untouched.

The bounds are chosen at each reorder from a sample of the table, as account-id quantiles holding about the
same number of rows each (`hive.prepare_account_operations_reorder`): about one range per 8 GB of heap, 65
on mainnet. Every massive sync's reorder chooses them anew and rewrites every partition, so the ranges are
rebalanced then. Between reorders, rows are inserted live into the partition of their account: those of the
active accounts' ranges and those of new accounts, which go to the last partition, open to `MAXVALUE`, grow.
The default partition holds the rows until the first reorder and stays empty after it. A partition that grows
too large in between can be split (see below).

Below PostgreSQL 18 the partitioned table has no foreign keys (`hive_account_operations_fk_1`, `_2` and `_3`), as
PostgreSQL 17 takes no `NOT VALID` foreign key on a partitioned table, and a validated one would be checked by a scan
of the whole table each time it is added again, after each massive sync and each partition swap. On 18 they are
`NOT VALID`, so they check only new rows, which `hived`, the table's only writer, inserts. On 17, then, the install
does not add them, `hive.restore_foreign_keys( 'hafd.account_operations' )` deletes their saved commands instead of
running them, a split does not add again the foreign keys it drops, and the update that partitions a plain table drops
them. A plain table, of a database created before, keeps them on 17 too.
`hive.account_operations_keeps_foreign_keys( server_version_num )` tells whether the table keeps them on a server of
that version, the current one by default. Without them, a reorder after a massive sync attaches its ranges, as on 18.

With `hive.account_operations_copyback = 'copy'`, the setting `hived` uses, `hive.proc_restore_indexes` returns
once the heap is copied into the ranges (`hive.account_operations_copyback_state()` is then `copying`), and
`hived` sorts the ranges itself, on as many pairs of connections at once as the restore has sessions (its own
and the helpers'): each claims a range (`hive.start_account_operations_range_copy()`), which creates the
range's table in the claiming transaction, fills it by `COPY ... FROM STDIN (FORMAT binary, FREEZE)` fed from
`COPY ( SELECT ... ORDER BY account_id, account_op_seq_no ) TO STDOUT` on the other connection, and ends it
with `hive.end_account_operations_range_copy(range, rows)`. Each range has a table of its own, created in the
transaction that copies it, so each is written frozen with its visibility map set, and none waits for another.
`hived` then calls `hive.proc_restore_indexes` again, which attaches the ranges (`hived`'s log shows
`Attached N sorted ranges of hafd.account_operations as its partitions`) and builds the indexes. With `insert`,
the ranges are sorted by `INSERT ... SELECT` in the restore's and the helpers' connections.

The indexes are built per partition, on the restore's and the helpers' connections at once
(`hive.restore_next_account_operations_partition_index()`): first each partition's index of
`hive_account_operations_uq1`, while the restore holds `hive.account_operations_cluster_index_lock_key()`, then
those of the other indexes, the largest partitions first. A partition's index is named after the table's
(`hive.account_operations_partition_index_name`, e.g. `hive_account_operations_uq1_p12`); for a constraint the
partition gets the constraint too, as `ADD CONSTRAINT` on a partitioned table attaches its partitions'
constraints but would build a new index beside a bare one. Once every partition has its index, the table's own
command only attaches them. `hive_account_operations_uq1` includes `account_id`, the partition key, so it is a
valid unique constraint of the partitioned table, and each partition's index of it is the partition's
clustering index. A restore stopped after the attach goes on with the partitions as they are
(`hive.account_operations_copyback_state()` is `attached`) and keeps the indexes already built.

A query with `account_id` among its conditions, as an account's history is read, is planned on that account's
partition alone. One without, e.g. by `operation_id` or `transacting_account_id`, which no index of the table
serves either, scans every partition; the pruning of old blocks and the removal of inconsistent data after a
crash delete by `operation_id` that way. PostgreSQL builds no index of a partitioned table `CONCURRENTLY`, so
`hived`'s index monitor builds an index an application registers on the table partition by partition, each
`CONCURRENTLY`, and then attaches them with a plain `CREATE INDEX` on the table
(`hive.concurrent_index_build_commands`).

After the live sync appends to the partitions, their rows drift out of `(account_id, account_op_seq_no)` order as
those of the plain table did. `hived` re-clusters them while it is live. The table
`hafd.account_operations_clustered_partitions` records, for each partition, its rows and its count of inserted rows
(`n_tup_ins` of `pg_stat_user_tables`) when it was last put in order: by the reorder that attached it, which records
the rows it sorted into it, by `CLUSTER`, or by its split. The rows inserted since, as many as that count grew by,
are the partition's unclustered tail (`hive.account_operations_partition_tails()`). The count is reset by a crash
or `pg_stat_reset`; a tail then counts the rows inserted since. The table is not dumped, as it names the partitions
by OID: a restored database, or one created before it, counts its partitions as ordered from `hived`'s first check.

`hived`'s index monitor (`haf_monitor`), which runs only in live sync, can re-cluster them. It is off by default
(`psql-account-operations-recluster-threads` 0), as explained below; with it on, it checks every 10 seconds for
partitions whose tail is at least `psql-account-operations-recluster-tail-percent` (10 by default) percent of the
rows they had when ordered and at least `psql-account-operations-recluster-min-tail-rows` (1,000,000) rows
(`hive.account_operations_partitions_to_cluster`). It runs
`hive.cluster_account_operations_partition( partition, lock_timeout )` for each, the longest tails first, on a
thread and connection of its own, at most `psql-account-operations-recluster-threads` at once. A partition larger
than `psql-account-operations-recluster-max-partition-mb` (2048 by default, indexes included; `0` lifts the cap) is
not clustered automatically: `hived` logs it once (`Not clustering hafd.account_operations_p12: its N MB are over
...`), and it is left to `hive.split_account_operations_partition` or an operator. `hived` logs each `CLUSTER` with
the partition's size and HAF's irreversible lag at its start
(`Clustering hafd.account_operations_p12: N rows inserted since it was ordered, ...; HAF's irreversible head is A s old`)
and, at its end, its duration, the rows it sorted, how long it waited for its lock and the irreversible lag then
(`Clustered hafd.account_operations_p12 in S s: R rows, W ms waiting for its lock; HAF's irreversible head was A s old
at its start and B s at its end`). `hive.cluster_account_operations_partition` returns that lock wait, or `NULL` when
the lock was not granted in time. A `CLUSTER` takes an `ACCESS EXCLUSIVE` lock on its partition,
which every read of the partition, e.g. an account history query of HAfAH, and `hived`'s writes into it wait for until
it ends, while the other partitions stay readable. Since `hived` writes a block's rows into the partitions of their
accounts, a `CLUSTER` holds its writes back for its whole length: the blocks it syncs meanwhile wait in its queue
(`psql-wal-queue-depth`, about 5 minutes of blocks by default) and are written once the `CLUSTER` ends, so the lag
logged at its end is about the most HAF's irreversible head fell behind. The `CLUSTER` waits at most 1 s for its lock, so that the sessions queued behind it are not held for longer; a
partition whose lock is not granted then is tried again 10 s later, a delay that doubles with each consecutive skip
up to 10 minutes. No `CLUSTER` starts while HAF's irreversible head (`hive.irreversible_head_age()`) is older than
`psql-account-operations-recluster-max-lag` (10 s), so that `hived` first catches up, e.g. after the `CLUSTER`s
before. A `CLUSTER` rewrites the partition and rebuilds its indexes: 40 s for 2.3 GB of rows and 1.7 GB of indexes, a tenth
of them out of order, with PostgreSQL 18 on a 32-thread host, so about 3 minutes for a mainnet partition of about 8 GB. `CLUSTER hafd.account_operations_p12;` does the same by hand.
`CLUSTER` on the table itself processes the partitions one after another.

The defaults aim at keeping HAF's irreversible head at most 30 s behind: a `CLUSTER` starts at most 10 s behind, and
at the rate above one of 2 GB takes about 20 s. That rate was measured on an idle local database, not on a live
mainnet node, whose partitions of about 8 GB are all over the cap, so the feature stays off until a measurement on a
live node, read from the log lines above, confirms the bound or sets other defaults. Turn it on with
`psql-account-operations-recluster-threads` 1: `CLUSTER`s running at once each hold `hived`'s writes back, and one
started while another runs can extend the stall past the bound. hived does not defer a partition's inserts while it
is clustered: it writes each block's rows of all tables in one statement (`hive.push_block`, and
`hive.set_irreversible` when it turns irreversible), and HAF's consistent block vouches for every row of the blocks
up to it, so holding back one partition's rows would either leave the history of its accounts behind a block HAF
reports as complete, or need a side table merged in afterwards under the same lock.

`hive.split_account_operations_partition( partition, parts )` splits a partition that grew too large into `parts`
partitions of about the same number of rows, at account-id quantiles of a sample of it, in one transaction, and
returns them (`account_operations_p12_0`, `account_operations_p12_1`, ...). It writes each part, in
`(account_id, account_op_seq_no)` order, into a new table with a `CHECK` constraint of its bounds, and builds the
partition's indexes on it from the saved commands of the table's indexes, as the restore does. Then it replaces the
partition by the parts, each attach a catalog change as after a reorder, and drops the partition. `ATTACH PARTITION`
would check the table's foreign keys by scanning each part, so they are dropped for the swap and added again
`NOT VALID`. It locks the table in `SHARE` mode from the start, after the tables its foreign keys reference, so its
writes, `hived`'s among them, wait for the whole split, while its reads go on until the swap, which takes an
`ACCESS EXCLUSIVE` lock for a catalog change. Run it where `hived`'s writes may stop for that long, e.g.
`SELECT hive.split_account_operations_partition( 'hafd.account_operations_p64', 4 );` with `hived` stopped. The next
reorder rebalances the ranges anew.

The partitions the reorder attached are no part of the extension, so `pg_dump` dumps them as tables attached to
`hafd.account_operations`, with their indexes. On restore, the table and its indexes come with the extension, and
attaching a partition already builds and attaches an index of each of the table's indexes on it, which the
dumped partition indexes would conflict with: restore with the table of contents `scripts/haf_restore_list.sh` prints
(`pg_restore -L`), which leaves them out, as `scripts/load_instance.sh` does. The partitions' indexes are then named
by PostgreSQL, until the next massive sync rebuilds them.

A database created before this version keeps its plain table, whose reorder copies the sorted ranges back as
described above. The update leaves the table as it is: its schema verifies against a partitioned one, as the
partitions are not compared. The partitioned layout comes with a database created anew, filled by a replay, or with
the update below.

###### Partitioning the plain table of an existing database

`hive_fork_manager_update_script_generator.sh --partition-account-operations` converts the plain table into the
partitioned layout in place, as the first step of the update's transaction (`hive_update.partition_account_operations()`),
so that a failure leaves the database on the deployed version with its plain table. No row is moved: the plain table,
renamed `hafd.account_operations_default`, becomes the default partition of a new, partitioned `hafd.account_operations`,
as a new database's default partition holds the rows until the first reorder. Its indexes and constraints are renamed as
a partition's (e.g. `hive_account_operations_uq1_default`) and created under their names on the new table before the
attach, its foreign keys too, so that the attach attaches them instead of building indexes or checking the foreign keys.
Below PostgreSQL 18 the foreign keys are dropped instead, as the partitioned table has none there (see above).
A default partition with no other partition has no bound to check, so the attach is a catalog change: the conversion took
0.03 to 0.08 seconds for tables of 1 and 40 million rows (121 MB and 4.9 GB), however large the table. The old table stays
in the extension and registered for `pg_dump`, as a new database's default partition is, and keeps its storage options,
which the reorder gives the partitions it attaches; the new table is added to the extension and gets the old one's owner,
privileges and comments. The views and routines that depend on the old table, its row type included, as the signature of
`hive.push_block` does, wherever they are (hive's, the contexts' views, an application's own views and functions), are saved,
dropped and recreated on the new table with their owners, privileges, comments and extension membership. A materialized
view on the table is filled again, which takes as long as its query. The conversion refuses, and the update fails without
changing the database, when another kind of object depends on the table (a column of its row type, a trigger, a rule), naming
it, and when a reorder of the table is in progress. It runs only in an update to another version: for a database at the new
version already, the script changes nothing and says so.

The table's rows stay in its default partition, read and written as the plain table's were, until a massive sync's restore
reorders them into range partitions as described above, so the faster restore starts with the next massive sync. Until then,
or until `hived` analyzes the table after a massive sync, the partitioned table itself has no statistics;
`ANALYZE hafd.account_operations;` gives it them.

The conversion cannot be undone in place. Running it on a production node (an API node, a long-running node) is the
operator's decision: stop `hived` and the applications, try it first on a copy of the node's database, and keep a backup.

#### Managing Table Vacuuming

`hived` is responsible for maintaining the integrity and performance of the database by executing
periodic vacuum operations at optimal moments. To enhance efficiency and prevent table bloat,
an API for managing table vacuuming has been introduced. This API allows applications to request
vacuuming for specific tables while ensuring that excessive vacuum operations do not negatively
impact system performance.

### Pruned mode

The HAF server can operate in a pruned mode that retains only recent blockchain data needed for live operation, reducing disk usage and time‑to‑first‑query while preserving correctness near head.

#### Configuration
- Enable pruning by starting hived with: `--psql-prune-blocks=<retention_blocks>`
- `<retention_blocks>` is the number of most recent blocks to keep in the HAF database.
- Use `--psql-prune-blocks=0` (or omit the flag) for non‑pruned (full) mode.

#### Key capabilities
- Concurrent startup: synchronize HAF and your application at the same time; no need to wait for HAF to reach live sync.
- Indexes preserved: pruning removes historical rows only; all HAF indexes remain to keep near‑head queries and ingestion fast.
- Sync pacing: HAF slows synchronization to track the slowest application, minimizing the gap to the head block and keeping only a small, bounded amount of raw blocks data.

#### Suitability
- Use pruned mode only if your application never requires raw HAF data older than the configured retention window.
- Applications may read raw HAF data within the window and/or materialize it into their own tables, but must not depend on data beyond retention.

#### Mode selection and switching
- Mode is determined by the hived parameter at initialization.
- You can switch from non‑pruned (full) to pruned by restarting with `--psql-prune-blocks=<retention_blocks>` and reinitializing as required by your deployment.
- You cannot switch from pruned to non‑pruned in place. To “unprune,” start with an empty data directory (or restore a full‑history backup) and perform a full sync.

#### Notice
- Pruning is supported only for applications that use the modern HAF application loop with stages and the `hive.app_next_iteration` function. Apps not using this loop are not supported in pruned mode.

###  API Functions

##### Requesting Table Vacuuming
Applications can request vacuuming for a table using the function **`hive.app_request_table_vacuum`**.
This function:
- Inserts a vacuum request for the specified table.
- Optionally checks if the table has been vacuumed recently to avoid redundant operations.
- Updates the request status to ensure that the vacuuming process is tracked properly.

###### Example Usage:
An application can request vacuuming of a specific table, ensuring that it has not been vacuumed
within a given interval. If the table was vacuumed recently, the request will be ignored.

```sql
-- Request vacuuming for 'my_table' in 'my_schema' if it has not been vacuumed in the last hour
SELECT hive.app_request_table_vacuum('my_schema', 'my_table', INTERVAL '1 hour');
```

###### Vacuum kinds
Both forms, `hive.app_request_table_vacuum(schema, table[, min_interval[, kind]])` and
`hive.app_request_table_vacuum(qualified_name[, min_interval[, kind]])`, take an optional `kind`.
`hived` runs each request outside a transaction and records its outcome (`vacuumed` or `failed`)
in `hafd.vacuum_requests`:

| kind | command run by `hived` |
|---|---|
| `'full'` (default) | `VACUUM FULL ANALYZE` |
| `'vacuum'` | `VACUUM (ANALYZE)` |
| `'analyze'` | `ANALYZE` |
| `'freeze'` | `VACUUM (FREEZE, ANALYZE)` |

`'full'` rewrites the whole table under an ACCESS EXCLUSIVE lock, so the application's own queries on
that table wait until it ends, and the new table has no visibility map. Do not use it on insert-only
tables, which have nothing to reclaim: autovacuum would not rebuild their visibility map for months,
and until then every index-only scan reads the heap. For periodic maintenance during massive sync use
`'vacuum'` or `'analyze'`, which run online.

Requests of different kinds for the same table are kept separately, and `min_interval` is checked
per kind, so a recent `'full'` does not suppress a `'freeze'`. When a `'full'` and another kind are
pending for one table, `hived` runs `'full'` first.

`hived` first waits at most one second for the lock a vacuum needs. When the table stays locked, for example
by an application transaction that writes it, `hived` logs that it skipped the vacuum, leaves the
request `requested` together with the table's other pending kinds, and retries at the next poll.
Each consecutive skip doubles the next wait, up to 60 seconds, and once a request has been skipped
for 30 minutes `hived` waits for the lock without a limit; meanwhile sessions that need the table queue
behind the waiting vacuum. `hafd.vacuum_requests` keeps the request's `skip_count` and `first_skip_time`
until the request is vacuumed or fails; requesting it again does not reset them.
`hived`'s own periodic vacuums always wait at most one second; they run a plain `VACUUM` of `hafd.contexts` and
`hafd.hive_state`, and in pruned mode a `VACUUM FULL` of the other `hafd` tables every 500,000 blocks.

```sql
-- Refresh planner statistics without rewriting the table
SELECT hive.app_request_table_vacuum('my_schema', 'my_table', INTERVAL '10 minutes', 'analyze');
```

###### Freezing tables after massive sync
`hive.app_restore_indexes(context)` requests a `'freeze'` vacuum of every table registered in the
context, and `hive.app_restore_indexes(context, table)` requests one for that table. `hived` runs
them after the transaction that called `hive.app_restore_indexes` commits, so applications which drop
and restore their indexes get all-visible tables without doing anything else.

An application that never drops its indexes does not call `hive.app_restore_indexes`, and must
request the freeze itself once its initial sync is done:

```sql
SELECT hive.app_request_table_vacuum('my_schema', 'my_table', _kind => 'freeze');
```

#### Using HAF built-in roles
Based on extensive experience with a diverse range of applications, it is recommended to configure Postgres roles
in accordance with the guidelines depicted in the image below. This illustration provides a comprehensive overview
of how to effectively leverage HAF built-in roles for both application-specific and administrative purposes.
![alt text](./doc/roles.png)

##### Impersonate roles
Usually the applications should have two roles, one which owns the context-creates it and modify application data,
and second which is used  only to read application outcome tables. Such setup separates private role which executes
an application algorithm from a role which is used by the public interface to have access to the application results.

Certain applications utilize a group of contexts which combines contexts from different applications. The owners roles
of grouped applications must be explicitly granted membership in the primary application owner role.
This guarantees that the main application owner role can edit group of contexts with hfm api (see 'hive.can_impersonate' ).

### Non-forking apps
It is expected that some apps will only want to process blocks after they become irreversible. 

For example, some apps perform irreversible external operations such as a transfer of funds on a blockchain which could result in a financial loss to the app's operator or users in the case of a blockchain fork. One of the most common examples of such an app would be be a transaction scanner used by an exchange to detect cryptocurrency deposits. 

Other apps require very high performance, and don't want to incur the extra performance overhead associated with maintaining the data required to rollback blocks in the case of a fork. In such case, it may make sense to trade off the responsiveness of presenting the most recent blockchain data in order to create an app that can respond to api queries faster and support more users.

HAF distinguish which appl will only traverse irreversible block data. This means that calls to `hive.app_next_iteration` will return only the range of irreversible blocks which are not already processed or NULL (blocks that are not yet marked as irreversible will be excluded). Similarly, the set of views for an irreversible context only deliver a snapshot of irreversible data up to the block already processed by the app.
The user needs to decide if an application is non-forking, he can do this during creation af a context with 'hive.app_create_context' and passing an argument
'_is_forking' = FALSE.

It is possible to change an already created context from non-forking to forking and vice versa with methods
`hive.app_context_set_non_forking(context_name)` and `hive.app_context_set_forking(context_name)`

:warning: **Switching from forking to non-forking appl will delete all its reversible data**

In summary, a non-forking HAF appl is coded in much the same way as a forking app (making it relatively easy to change the app's code to operate in either of these two modes), but a non-forking app only served up information about irreversible blocks.

### Sharing tables with other HAF apps
If an app wants to expose some of its tables for reading by other apps, then it  only needs to grant the SELECT privilege on such tables to hive_applications_group.
```
GRANT SELECT ON my_table TO hive_applications_group;
```
:warning: An app which uses tables exposed by another app must be written taking into account that apps work at different speeds, and they may contain data computed for different forks and block ranges.

### Important notice about irreversible data
:warning: **Although reversible and irreversible block tables are directly visible to apps, these tables should not be queried directly. It is expected that the structure of the underlying tables may change in the future, but the structure of a context's views will likely stay constant. This means that any app which ignores this warning and directly reads the blockchain tables instead of the views may need to be refactored in the future to use newer versions of the fork manager.**

### Examples of the app
Two app examples written in Python3 were prapared. Both programs use `sqlalchemy` package as a database engine. The apps are very simple: both of them collect the number of transaction per day and prepare histograms in a table named `trx_histogram`.

One is a non-forking app: it only operates on blocks after they become irreversible. The second app works on the most recent blocks in the blockchain and supports rolling back its data whenever there is a blockchain fork.These example apps are here:
- forking app [doc/examples/hive_fork_app.py](./doc/examples/hive_fork_app.py)
- non-forking app [doc/examples/hive_non_fork_app.py](./doc/examples/hive_non_fork_app.py)
- forking app with a state provider [doc/examples/hive_accounts_state_provider.py](./doc/examples/hive_accounts_state_provider.py)

The forking and non-forking app are very similar, the only difference is in the lines which create a 'trx_histogram' table: the table in the forking app
inherits from`hive.trx_histogram` to register it into the context 'trx_histogram'. Here is a diff of the two apps:
```diff
--- hive_non_fork_app.py
+++ hive_fork_app.py
@@ -6 +6 @@
-SQL_CREATE_HISTOGRAM_TABLE = """
+SQL_CREATE_AND_REGISTER_HISTOGRAM_TABLE = """
@@ -11 +11,2 @@
-    """
+    INHERITS( hive.{} )
+    """.format( APPLICATION_CONTEXT )
@@ -51 +52 @@
-        db_connection.execute( SQL_CREATE_HISTOGRAM_TABLE )
+        db_connection.execute( SQL_CREATE_AND_REGISTER_HISTOGRAM_TABLE )
```

To switch from non-forking app to a forking one, all the app's tables have to be registered in contexts using the `hive.app_register_table` method.

### apps without their own tables
It turns out that some apps may not need to collect data into their own specific tables, because tables of the Hive Fork Manager
contain all the data the need. One example of such an app is the `HAF Account History (aka hafah)` app. Such apps do not need to create contexts and implement "the HAF app algorithm".
Instead such apps can just read the data for the current HEAD BLOCK using the views:
* hive.account_operations_view
* hive.accounts_view
* hive.blocks_view
* hive.transactions_view
* hive.operations_view_extended
* hive.operations_view
* hive.transactions_multisig_view
* hive.applied_hardforks_view

#### It is possible to get only irreversible block data
The apps without their own tables may be interested only in data from blocks that have become irreversible.
Here are views which return only irreversible data:
* hive.irreversible_account_operations_view
* hive.irreversible_accounts_view
* hive.irreversible_blocks_view
* hive.irreversible_transactions_view
* hive.irreversible_operations_view
* hive.irreversible_operations_view_extended
* hive.irreversible_transactions_multisig_view
* hive.irreversible_applied_hardforks_view


## Shared lib
There are some functions that can be done efficiently only with low-level code such as C/C++. Moreover, sometimes there is a need to
reuse some code already working in hived, and execute it inside Hive Fork Manager or a HAF app. One example is parsing an operation's JSON to get the list
of accounts impacted by the operation. Such functionality was already implemented in hived and there is no sense to implement this code again in a new language.
The folder 'shared_lib' contains an implementation of a shared library which is loaded and used by Hive Fork Manger extension.
The apps may call functions from this library with the SQL interface prepared by the extension.

## State Providers Library
There are examples of HAF apps that generated generic data such that their tables could be used by a wide range of other HAF apps.
The tables present in a more convenient way some part of the blockchain state included in the original block data.
Some of the common apps are embedded inside hive_fork_manager in the form of state providers: tables definitions and the code which fill these tables with data.

### Basic concept
A state provider is a SQL code that contains tables definitions and methods which fill those tables. An app may import a state provider with the SQL command `hive.app_state_provider_import( _state_name, _context )`. 

During import, new tables are created and registered in the app's context. Next, during block processing, the app needs to call `hive.app_state_provider_import( range_of_blocks )` to update the tables created by imported states providers.

The import of 'state providers' must be done by an app before any call of its massive sync or hive.app_next_block (in other words, the state providers must be imported before any blocks are processed). Repeating an import more than once does nothing.

The available state providers are `ACCOUNTS` and `METADATA`. The `KEYAUTH` state provider was removed: importing it raises an error. Apps that need account authorities use the [l2_framework](https://gitlab.syncad.com/hive/l2_framework) HAF app, which keeps block-versioned authority tables. The authority extraction functions `hive.get_keyauths`, `hive.get_genesis_keyauths` and `hive.get_hf09_keyauths`, `hive.get_hf21_keyauths`, `hive.get_hf24_keyauths` remain available.

### A state provider structure
Each state provider is a SQL file placed in the `state_providers` folder and defines these functions:

* `hive.start_provider_<provider_name>( context )`
  The function gets app context name and creates tables to hold the state.
  The tables name have format `hive.<context_name>_<base table_name>` and returns list of created tables names.

* `hive.update_state_provider_<provider_name>( first_block, last_block, context )`
  The function updates all 'state providers' tables registered in the context.

* `hive.drop_state_provider_<provider_name>( _context hafd.context_name )`
  The function drops all tables created by the state provider for a given context.

### How to add a new state provider
The template for creating a new state provider is here: [state_providers/state_provider.template](state_providers/state_provider.template).
You may copy the template, change the file extension to .sql,  add it to the CMakeLists.txt, and change '<provider_name>' in the new file to a new state provider name.
After this, the enum `hafd.state_providers` has to be extended with the new provider name.

### State providers and forks
When the context is a non-forking one, then the state provider's tables are not registered to be rewound during a fork servicing. When the context
is a forking one, the state provider's tables are registered with the forking mechanism and will be rewound during forks, just like the app's tables. When the context is changing from a non-forking to a forking one, then the provider's tables are registered to be rewound in the case of a fork.

### State providers API
Apps can import, update and drop state providers with these functions:
* `hive.app_state_provider_import( state_provider, _context )`
* `hive.app_state_providers_update( _first_block, _last_block, _context )`
* `hive.app_state_provider_drop( state_provider, _context )`


### Why we introduced States Providers instead of delivering regular apps?
The problem is that HAF apps work with different speeds, so they work on data snapshots from different blockchain times.
If we delivered state providers as regular apps, then all user apps won't be synchronized with the delivered apps, and the user's apps might read data from prepared apps which is not synced to their own blockchain time.

### Why we introduced The States Providers instead of extending the set of reversible/irreversible tables?
There is one big difference between reversible data and other tables - reversible data are only inserted or removed ( whole rows are inserted or removed )
, other tables can also be updated ( fields in particular row may be updated ). Whole reversible/irreversible mechanics is based on assumption
that the rows are only inserted or removed when a fork is serviced. 

### Disadvantages
Each app which imports any 'state provider' gets the tables exclusively for its PostgreSQL Role. A lot of data may be
redundant in the case when a few apps use the same state provider because each of them has its own private instance of its tables.
It may look redundant for some cases, but indeed there is no other method to guarantee consistency between the provider's
state and other app's tables. Even small differences between head blocks of two apps may result in large differences between contents of their provider's tables

## Important implementation details
### REVERSIBLE AND IRREVERSIBLE BLOCKS
IRREVERSIBLE BLOCKS is a set of database tables for blocks which the blockchain considers irreversible - they will never change (i.e. they can no longer be reverted by a fork switch).
These tables are defined in [src/hive_fork_manager/irreversible_blocks.sql](./irreversible_blocks.sql). Hived may push massivly block data into irreversible tables and the data may be temporarily inconsistant.

Hived pushes MASSIVE_SYNC_EVENT and NEW_IRREVERSIBLE_EVENT to mark the block number for which data is consistent so that it can be read directly from the irreversible tables.

REVERSIBLE BLOCKS is a set of database tables for blocks which could still be reverted by a fork switch.
These tables are defined in [src/hive_fork_manager/reversible_blocks.sql](./reversible_blocks.sql)

Each app should work on a snapshot of block information, which is a combination of reversible and irreversible information based on the current status of the app's context (status being the state of the app's last processed block and the associated fork for that block).

Because apps may work at different speeds, the fork manager has to hold reversible blocks information for every block and fork not already processed by any of the apps. This requires an efficient data structure. Fortunately the solution is quite simple - it is enough to add
a fork id to the block data inserted by hived to the irreversible blocks table. The fork manager manages forks ids - 
information about each fork is stored in the hafd.fork table. When 'hived' pushes a new block with a call to `hive.push_block`, the fork manager adds information about the current fork to a new reversible data row. Reversible data tables are presented in a generalised form in the example below:

| block_num| fork id | data      |
|----------|---------|-----------|
|    1     |    1    |  DATA_11  |
|    2     |    1    |  DATA_21  |
|    3     |    1    |  DATA_31  |
|    2     |    2    |  DATA_22  |
|    3     |    2    |  DATA_32  |
|    4     |    2    |  DATA_42  |
|    4     |    3    |  DATA_43  |

If an app is working on fork=2 and block_num=3 (this information is held by `hafd.contexts` ), then its snapshot of data for the example above is:

| block_num| fork id | data      |
|----------|---------|-----------|
|    1     |    1    |  DATA_11  |
|    2     |    2    |  DATA_22  |
|    3     |    2    |  DATA_32  |

This means that the snaphot of data for an app with context `app_context` can be obtained by filtering blocks and forks with a relativly simple SQL query like:
```
SELECT
      DISTINCT ON (block_num) block_num
    , fork_id
    , data
FROM data_reversible
JOIN hafd.contexts hc ON fork_id <= hc.fork_id AND block_num <= hc.current_block_num
WHERE hc.name = 'app_context'
ORDER BY block_num DESC, fork_id DESC
```
Remark: The fork_id is not a part of the real blockchain data, it is an artifact created by the fork manager, and may differ across instances of an app running in different HAF databases.

### EVENTS QUEUE
The events queue is a table defined in [src/hive_fork_manager/events_queue.sql](./events_queue.sql). Each row in the table represents an event. Each event is defined with its **id**, **type** and BIGINT **block_num** value. The `block_num` value has different meaning for different types of events:

|   event type     | block_num meaning                                           |
|----------------- |-------------------------------------------------------------|
| BACK_FROM_FORK   | fork id of corresponding entry in `hafd.fork`               |
| NEW_BLOCK        | number of the new block                                     |
| NEW_IRREVERSIBLE | number of the latest irreversible block                     |
| MASSIVE_SYNC     | the highest number of blocks pushed massively by hived node |

Events are ordered by the **id**, thus events that happen earlier have lower ids than subsequent events. The events queue is traversed by an app when it calls `hive.app_next_block` - the lowest event from all events with an id higher than the `event_id` stored in the app's context is chosen and processed, and at the end the context's 'event_id' is updated.

#### Optimizaton of forks
There are situations when an app doesn't have to traverse the events queue and process all the events. When there are `BACK_FROM_FORK` events ahead of a context's `event_id`, then the app can ignore all events before the fork with lower `block_num` (because all such blocks have been reverted by a fork switch). Here is a diagram to show this situation:
![](./doc/evq_events_optimization.png)

The optimization above is implemented in [src/hive_fork_manager/app_api_impl.sql](./app_api_impl.sql) in function `hive.squash_events` (which is automatically called by the `hive.app_next_block` function).

#### Optimizations of MASSIVE_SYNC_EVENTs
MASSIVE_SYNC_EVENTs are squashed - it means that the context is moved to the newest MASSIVE_SYNC_EVENT. MASSIVE_SYNC_EVENTS ensures that older blocks
are irreversible, so there is no sense to process lowest events.

#### Removing obsolete events
Once a block becomes irreversible, events related to that block which have been processed by all contexts (apps) are no longer needed by apps. These events are automatcially removed from the events queue by the function `hive.set_irreversible` (this function is periodically called by hived when the last irreversible block number changes).

#### Using hive_fork_manager_update_script_generator.sh to upgrade existing HAF database
When using HAF database, you may want to update already installed extension instead of dropping it and installing new database and filling it with data again. Using `hive_fork_manager_update_script_generator.sh` script located in `/build/extensions/hive_fork_manager`.

To use this script you have to rebuild the project and then run `hive_fork_manager_update_script_generator.sh`. If you did not build your PostgreSQL server and HAF database with recommended methods (setup scripts) you may need to use flags `--haf-admin-account=NAME` and `--haf-db-name=NAME` to change default values (haf_admin, haf_block_log).

#### How the Update Works

0. **Refuse contexts with the removed KEYAUTH state provider**
   When any context still has `KEYAUTH` registered in `hafd.state_providers_registered`, the script exits with code 6 and names those contexts, without changing the database.
   The update does not drop the provider's tables itself, because they are registered in the app's context and the app's own objects may depend on them.
   The operator upgrades the applications owning these contexts first (or drops the provider on the deployed version with `SELECT hive.app_state_provider_drop('KEYAUTH', '<context>')`, or removes the context), then runs the update again.

1. **Determine Update Feasibility**
   The script first checks if the update is possible by creating a temporary database with the new version of the `hive_fork_manager`.
   It computes the database hash using a "naked" database (only the core extension is installed, without any contexts or block data):
    - Functions from the `update.sql` file are added to the new database. This file creates a temporary schema, `hive_update`, containing utility functions for the update process.
    - Functions within the `hive_update` schema compute the database hash. The hash is based on:
        - Column definitions of tables in the `hafd` schema (excluding tables created by state providers).
        - The bodies of `start_providers` functions that are actively used in the database being updated.

2. **Compute Database Hash for the Current Database**
    - A similar procedure as above is used to compute the hash for the database being updated.
    - The `hive_update` schema is injected into the existing database using the new version's sources, it means the same
      hash algorith is used for old and new version.

3. **Compare Database Hashes**
    - The hash of the "naked" `hive_fork_manager` database is compared with the hash of the current database:
        - If the hashes are **equal**, it indicates no structural differences exist between the old and new `hafd` schema or state providers, and the update is deemed possible.
        - If the hashes **differ**, the update is impossible, and the procedure terminates.

4. Generate update extension sql script
5. Checks for any tables using types or domains from the `hive` schema:
        - If such tables exist, the update is aborted because their columns would be removed when the `hive` schema is dropped.
6. The remaining steps run in one transaction, so when any of them fails the database stays on the deployed version with all its objects:
    - Given `--partition-account-operations`, a plain `hafd.account_operations` is converted into the partitioned layout
      (see 'Partitioning the plain table of an existing database').
    - Every view, materialized view (with its indexes), function and procedure outside the `hive` and `hafd` schemas that depends,
      directly or through other objects, on anything in the `hive` schema is saved to the `deps_saved_ddl` table: its definition,
      owner, privileges and comments. These objects would otherwise be cascade-deleted when the schema is dropped.
      Any other object that depends on the `hive` schema (for example a column default or an index calling a `hive` function)
      cannot be saved: the update fails and names it.
    - The update process executes the command: `ALTER EXTENSION hive_fork_manager UPDATE`.
        - The update script performs the following steps:
            - The `hive` schema is dropped along with all its content. The `hafd` schema remains unmodified.
            - A new version of the `hive` schema is created, containing only runtime code and excluding tables.
    - Saved objects are restored, each once and on its own, in the order their dependencies allow: a view built on views of
      several contexts is restored once all of them are. An object that cannot be restored (for example a view calling a `hive` function the new version
      no longer has) fails the update, and the error names it.
    - Functions connected to the 'shared lib' are verified to ensure they use the correct version of the shared library.

When the deployed version differs from the new one, the database does not accept connections while the update runs:
the script opens its own session first, then disallows connections to the database (`ALLOW_CONNECTIONS false`) and ends
every other client session, so a client (an app, PostgREST, pgbouncer) cannot take locks the update conflicts with.
Connections are allowed again when the script ends, whether the update succeeded or failed. If the script is killed before
that, its next run allows them again.

**Warning**: The update check ensures that the database schema structure allows for the update, but it **does not guarantee compatibility of the shared library (written in C++)** with the current table content.
While most updates are compatible, changes in the shared library may introduce functionality that conflicts with the existing data.


### CONTEXT REWIND
Context_rewind is the part of the fork manager which is responsible for registering app tables and the saving/rewinding operation on the tables to handle fork switching.

Apps and hived shall not directly use any function from the [src/hive_fork_manager/context_rewind](./context_rewind/) directory.

An app must register any of its tables which are dependant on changes to hive blocks. Any table is automatically registered during its creation into context only when it inherits from hive.<context_name> table. Base table `hive.<context_name>` is always created when a context is created.

```
CREATE TABLE table1( id INTEGER ) INHERITS( hive.context )
```

Data from 'hive.<context_name>' is used by the fork manager to rewind operations. Column 'hive_rowid' is used by the system to distinguish between edited rows. During table registration, a set of triggers are enabled on the table that record any changes. 

Moreover a new table is created - a shadow table whose structure is a copy of the registered table + columns for operation registered tables. A shadow table is the place where triggers record the changes to the associated app table. A shadow table is created in the 'hive' schema and its name is created using the rule below:
```
hafd.shadow_<table_schema>_<table_name>
```
It is possible to rewind all operations stored in shadow tables with `hive.context_back_from_fork`

Because the triggers add some significant overhead when modifying app tables, in some situations it may be necessary to temporarally disable the triggers for the sake of better performance. To do this there are functions: 
* `hive.detach_table` to remove triggers
* 'hive.attach_table' to add triggers. 

When triggers are disabled, no support for fork management is enabled for a table,
so the app should solve the situation. In most cases this should only be done when irreversible blocks being processed, in which case no forks can happen there.

It is quite possible that apps which use the fork system will want to change the structure of its registered tables. This is possible only when coresponding shadow tables are empty. This means, that before an upgrade to the schema, the app must be in a state in which there is no pending fork. The system will block ( raise an exception ) 'ALTER TABLE' command if the corresponding shadow table for the table which is being altered is not empty.

When a table is edited, its shadow table is automatically adapted to the new structure (the old shadow table is dropped and a new one is created with the new structure).

## Database structure
### Fork manager
![alt text](./doc/evq_fork_db.png)

#### Reversible blocks
Tables for reversible blocks are copies of irreveersible + columns for fork_id
##### hafd.blocks_reversible
##### hafd.transactions_reversible
##### hafd.transactions_multisig_reversible
##### hafd.operations_reversible

### CONTEXT REWIND
![alt text](./doc/evq_context_rewind_db.png)

## SQL API
The set of scripts implements an API for the apps:
### Public - for the user
#### HIVED API
The functions which are used by hived
##### hive.back_from_fork( _block_num_before_fork )
Schedules back from fork

###### Schema verification

##### hive.push_block( _block, transactions[], signatures[], operations[] )
Push new block with its transactions, their operations and signatures

##### hive.set_irreversible( _block_num )
Marks a block as irreversible

#### hive.end_massive_sync(block_num)
After finishing a massive push of blocks, hived will invoke this method to schedule a MASSIVE_SYNC event. The parameter `_block_num`
is the last massively synced block - head or irreversible blocks.

#### hive.massive_sync_contexts()
The contexts a massive sync leaves behind: those not in their `live` stage, attached or detached (an application runs its massive sync detached), the furthest behind first, each with its
`current_block_num`, the `max_lead_blocks` registered with `hive.app_set_massive_sync_pacing` (NULL when not registered), the
`head_block` committed by `hive.end_massive_sync` and the `available_block` the context may be given now: the head, or for a consumer
the operation stage holds back, at or below its hold, `hive.operation_stage_hold( current_block_num )`. `hived` paces a massive
sync from it, measuring each lead from `available_block`, and logs its spread, measuring each lag from the head.
Each also has its current `stage` (NULL before its first iteration) and `processing_blocks`, FALSE while the context is finalizing
(`hive.app_set_finalizing`) or in a massive stage other than the one of its stages furthest from the head. Such a stage starts near
the head, where an application restores its indexes or finalizes before it processes blocks again (e.g. hivemind's
`MASSIVE_WITH_INDEXES`), so `hived` does not pace the context meanwhile, whether or not it cleared its registration.
Each also has its `last_active_at` (`hafd.contexts.last_active_at`): `hived` does not pace a context for which neither it nor
`current_block_num` changed for `psql-massive-sync-pacing-stall-time` seconds, as one whose application is not running.

#### hive.massive_sync_pacing_contexts()
The contexts `hived` paces a massive sync for (`hive.app_set_massive_sync_pacing`): those of `hive.massive_sync_contexts()` that registered a maximum lead
and are processing blocks, each with its `current_block_num`, `max_lead_blocks` and the `head_block` committed by `hive.end_massive_sync`.

#### hive.operation_stage_consumers( _cap_bytes, _lookahead_blocks ), hive.operation_stage_next_chunk( ... ), hive.operation_stage_create_chunk( _first_block ), hive.operation_stage_register_chunk( _first_block, _row_count ), hive.operation_stage_release( ... )
`hived`'s stager of the shared operation stage (see `hive.app_attach_staged_operations`). `hive.operation_stage_consumers` lists
the consumers, the slowest first, with the bytes of the chunks each still needs and whether that fits the cap (`retained`);
a consumer named in `_ignored` (the ones `hived` ignores already) is retained again only once it needs no more than the cap less two
chunks (`hive.operation_stage_chunk_estimate()`) and also reads from the chunk of the slowest other consumer retained, or with none from
the fastest consumer's chunk, so that retaining it again never lowers the chunk `hived` loads from, and one whose need swings by up to two
chunks around the cap (about one and a half for a consumer trailing about one cap behind the front) keeps its state instead of being retained and ignored by turns; a retained one is ignored as soon as it needs more than the cap. `hive.operation_stage_next_chunk`
and `hive.operation_stage_release` take the same `_ignored`.
`hive.operation_stage_next_chunk` names the chunk to load next; `hive.operation_stage_create_chunk` creates it and returns the
query of its rows, which `hived` streams by `COPY ... FREEZE` before `hive.operation_stage_register_chunk` and the commit;
`hive.operation_stage_release` drops, each with a lock timeout, the chunks no retained consumer needs, except that it keeps those an
ignored consumer still needs while they fit what the cap holds beyond the slowest retained consumer's need, dropping the lowest first. Applications cannot call
the last four.

#### hive.operation_stage_leads( _cap_bytes, _lookahead_blocks ), hive.operation_stage_chunk_estimate()
The staged chunks `hived`'s massive sync pacing logs with each stage consumer's lead; they do not bound the lead, so a consumer
paced at its registered maximum lead may need more than the cap and be ignored. `lead_bytes` is what the consumer needs
(`hive.operation_stage_consumers`) beyond the consumer that needs least, and `max_lead_bytes` what `_cap_bytes` holds beyond
that one, within which no chunk a consumer still needs is dropped for room, even while it is ignored; `NULL` when the cap holds nothing beyond it, so no lead fits. A chunk not staged yet counts as
`hive.operation_stage_chunk_estimate()`: the average staged chunk, or before any is staged `hafd.operations`' average 10,000 blocks.

#### hive.operation_stage_hold_key(), hive.operation_stage_hold( _current_block_num ), hive.operation_stage_take_coverage()
While HAF dumps a massive sync, `hived`'s stager holds the session-level advisory lock `hive.operation_stage_hold_key()`, and
`hive.operation_stage_hold( _current_block_num )` is the last block a consumer at `_current_block_num` may be given: with `B` the
last block of the last whole chunk at or below HAF's consistent block, `B` once that chunk is staged or the consumer is at or past
`B`, and `B - 10000` until then. It is NULL, and holds no one, while no
session holds the lock (the stage off, `hived` stopped, or HAF's head idle) or HAF is live. `hive.app_next_iteration` and
`hive.app_next_block` give a consumer no block past it (`hive.app_block_limit`). `hive.operation_stage_take_coverage()` counts
and deletes the attaches `hive.app_attach_staged_operations` recorded, per context, as `covered` and `fallback`; applications
cannot call it.

#### hive.disable_indexes_of_irreversible( _policy )
There are some indexes created by the extension on irreversible block data. Those indexes may slow down massive dumps of blocks data by hived. This function drops and saves description of indexes and FK constraints created on irreversible blocks table. Hived will use this function before starting massive sync of blocks.
`_policy` is hived's `psql-massive-index-policy`: `'drop-all'` (default) drops every index, `'keep-monotonic'` only those with `massive_sync_class = 'defer'` in `hafd.indexes_constraints`.

#### hive.enable_indexes_of_irreversible()
It restores indexes and FK constarint dropped and saved by the function above.

#### hive.connect( _git_sha, _block_num, _pruning )
The Hive node (hived) calls this function each time it starts synchronization with the database. This function
clear irreversible data from inconsistent blocks (blocks which are not fully dumped during previous connection) and
saves information about the connection occurence into table hived_connections.
- **_git_sha** - is a GIT version of hived code
- **_block_num** - head block number for which the hived is synchronized
- **_pruning** - block pruning option

#### hive.set_irreversible_dirty()
Sets 'dirty' flag, what marks irreversible data as inconsistent.

#### hive.set_irreversible_not_dirty()
Unsets 'dirty' flag, what marks irreversible data as consistent.

#### hive.is_irreversible_dirty()
Reads the 'dirty' flag.

#### APP API
The functions which should be used by a HAF app

##### hive.app_create_context( _name, _schema, _is_forking = TRUE, _is_attached = TRUE, _stages = NULL )
Creates a new context. Context name can contain only characters from the set: `a-zA-Z0-9_`.
- '_schema' name of postgreSQL schema used by context to hold there its views
- '_is_forking' sets contexts as forking or non-forking.
- '_is_attached' if create attached or not attched context
- '_stages' optional array of stages used by `hive.app_next_iteration`. A context without stages gets `hive.default_stages()`
  (MASSIVE_PROCESSING from 100 blocks to the head in batches of 1000 blocks, then live) at its first `hive.app_next_iteration`, with a NOTICE.

##### hive.app_context_set_stages( _contexts, _stages )
Replaces the stages of existing contexts. The stages are validated like those passed to `hive.app_create_context`:
names and distances to the head block must be unique, and the live stage must be present.

##### hive.app_remove_context( _name hafd.context_name )
Remove the context and unregister all its tables.

##### hive.app_next_block( _context_name )
##### hive.app_next_block( _array_of_contexts )
Returns `hive.blocks_range` -range of blocks numbers to process (or NULL if no blocks to process).
It is the most important function for any app.
To ensure correct work of the fork rewind mechanism, any app must process returned blocks and modify their tables according to blockchain state on time where the returned block is a head block.

If NULL is returned, then there is no block to process, or events which did not deliver blocks were processed. 

Returns range of blocks to process. If first and last blocks in the range are the same, then an app must process the one returned block. If more than one block is returned (i.e. last_block -first_block > 0), it means that hived
executed a massive sync (or that the app has been started later than HAF server started receiving blocks) and a large number of irreversible blocks have been added to the HAF database that the app has not yet processed. The app can opt to process these blocks massively without
fork control (detach of context is required first) or it can still process them one by one (process the first_block in the range and then again call `hive.app_next_block` to get the next block, but such blocks will be processed slower than processing them in massive sync mode because of the overhead from the triggers on the app's tables that support block rewinding).

hive.app_next_block cannot be used when a context is detached - in such case an exception is thrown.

##### hive.app_context_detach( context_name )
##### hive.app_context_detach( array_of_contexts )
Detaches triggers attached to tables registered in a given context or contexts. It allows to do a massive sync of irreversible blocks without overhead from triggers. The context's views are recreated to return only all irreversible data.

##### hive.appproc_context_attach( context_name )
##### hive.appproc_context_attach( array_of_contexts )
Stored procedures. Enables triggers attached to registered tables in a given context. The context `current_block_num` cannot
be greater than the latest irreversible block. The context's views are recreated to return both reversible and irreversible data limited to the context's current block.


##### hive.app_context_attach( context_name )
##### hive.app_context_attach( array_of_contexts )
:warning: These functions have been deprecated and will be removed in future releases. They perform the same tasks as their procedural equivalents presented above, which should be used instead.
Committing pending transaction with 'COMMIT' after attaching context is mandatory, otherwise intermittent problems with finding a first event to process will occur - race conditions
between hived process and an application being moving to the next event after attach.

##### hive.app_context_is_attached( context_name )
Returns TRUE when a given context is attached. It will throw an exception when there is no a context with the given context_name.
Committing pending transaction with 'COMMIT' after attaching context is mandatory, otherwise intermittent problems with finding a first event to process will occur - race conditions
between hived process and an application being moving to the next event after attach.

##### hive.app_context_are_attached( array_of_contexts )
Equivalent of 'hive.app_context_is_attached' for a group of contexts. When an array of contexts consists attached and detached
contexts, then an exception is raised.

##### hive.app_set_current_block_num( _context_name )
##### hive.app_set_current_block_num( _array_of_contexts )
Apps should call this to set the last block of a batch of blocks processed during a massive sync.
Function will throw if it is call on an attached context (when app is processing blocks one-at-a-time).

##### hive.app_get_current_block_num( _context_name )
##### hive.app_get_current_block_num( _array_of_contexts )
Returns last block processed by the app.

#### hive.app_context_exists( context_name )
Returns TRUE when a context with the given name exists.

#### hive.app_register_table( table_name, context_name );
Register a not-already-registered table with name 'table_name' into context. It enables creation of app which automatically supports forks.

#### hive.app_get_irreversible_block( context_name DEFAULT '' )
Returns last irreversible block number, or 0 if there is no irreversible block.
When the default is passed (hive.app_get_irreversible_block() ), then it returns the current top irreversible block num known by the hive fork manager.

#### hive.app_is_forking( context_name )
Returns boolean information if a given context is forking ( returns TRUE ) or non-forking ( returns FALSE )

#### hive.app_is_forking( _array_of_contexts )
Equivalent of 'hive.app_is_forking' for a group of contexts. When an array of contexts consists forking and non-forking
contexts, then an exception is raised.

#### hive.app_context_set_non_forking( _context_name )
Sets given context as non-forking - means process only irreversible data. All the context's reversible data will be deleted.
The context will back to last processed irreversible block. 

#### hive.app_contexts_set_non_forking( _array_of_contexts )
Equivalent of 'hive.app_contexts_set_non_forking' for a group of contexts.

`hive.app_context_set_non_forking` recreates the contexts' views, so that they read irreversible data only. Replacing a view
takes an `ACCESS EXCLUSIVE` lock on it, held until the caller's transaction ends: queries reading the views wait until then,
so commit soon after the switch. Nothing is recreated when all the contexts are already non-forking.

#### hive.app_context_set_forking( _context_name )
Sets given context as forking - means process also reversible data and rewind them during back form abandoned fork.

#### hive.app_context_set_forking( _array_of_contexts )
Equivalent of 'hive.app_context_set_forking' for a group of contexts.

`hive.app_context_set_forking` builds the `hive_rowid` index of every table registered in the contexts, in the caller's
transaction, unless a valid index of that name already exists; on a big table that keeps the transaction, and with it the
xmin horizon of the whole database, open for as long as the build lasts. Build them ahead with `hive.app_create_rowid_index`.

After the index builds it recreates the contexts' views, so that they read reversible data from the next block on. Replacing
a view takes an `ACCESS EXCLUSIVE` lock on it, held until the caller's transaction ends: queries reading the views wait until
then, so commit soon after the switch. Nothing is recreated when all the contexts are already forking.

#### hive.app_create_rowid_index( _context, _table_schema, _table_name )
Builds the `hive_rowid` index of a table registered in the context, the index `hive.app_context_set_forking` would otherwise
build, so an application can build it ahead of its switch to forking. Nothing is built when a valid index of its name
(`hive.get_rowid_index_name`) exists; an invalid one, left by a failed or cancelled build, is dropped and rebuilt.
The index is built in the caller's transaction (not `CONCURRENTLY`), so call it in a short transaction of its own, once per
table before `hive.app_context_set_forking`, or after each committed massive iteration. An index the application builds itself
with `CREATE INDEX CONCURRENTLY` under that name, on `hive_rowid`, is kept as well.
A table not registered in the context raises, and only a role that may act as the context's owner can call it.
`hive.app_context_set_non_forking` drops the indexes again. Not available in the lite schema.

#### hive.app_set_massive_sync_pacing( _context, _max_lead_blocks )
Asks `hived` not to leave the context behind during a massive sync (replay or P2P sync), stored in `hafd.contexts.massive_sync_max_lead`.
While the context is attached, not in its `live` stage, and trails the head committed by `hive.end_massive_sync` by more than
`_max_lead_blocks`, `hived` pauses dumping new blocks, which also stops its block application, and resumes once the context is within
75% of `_max_lead_blocks`. The lead is density-aware: `_max_lead_blocks` also allows `_max_lead_blocks` times hived's
`psql-massive-sync-pacing-dense-ops-per-block` (default 20) operations, and the context holds the pause only while it trails by more than
both, so in the sparse early chain it may trail by more blocks (see src/sql_serializer/README.md). A context that holds the pause for `psql-massive-sync-pacing-max-pause` seconds (default 1800) is ignored
until it is back within 75%, and one whose application does not move it for `psql-massive-sync-pacing-stall-time` seconds (default 600) is
not paced until it moves, so a stopped application cannot stall `hived`. A context finalizing or in a massive stage after its first
(`processing_blocks` of `hive.massive_sync_contexts()`) is not paced, and pacing ends `psql-massive-sync-pacing-release-distance`
blocks (default 2,000,000) before the end of the massive sync. Live sync is never paced, and `psql-massive-sync-pacing=false`
ignores every registration (see src/sql_serializer/README.md). In hived's default `psql-massive-sync-pacing-mode` `spread`, a context
that trails the fastest paced context is measured against that context's block instead of the head, so HAF stays within the maximum lead
of the fastest application. `NULL` or `0` clears the registration; a negative value raises.
Only a role that may act as the context's owner can call it. Nothing is registered by default. A maximum lead of 100,000 to 300,000 blocks
is recommended for an application that keeps up with the others: the lead buys the sharing of PostgreSQL's buffer cache, so it should be
about the window that keeps the applications' working set in memory. In a steem-20 full replay (haf#600) a lead of 1,000,000 blocks and
more doubled hivemind's waits on data file reads from 72M to 84M, and tightening it to 300,000 cut them by 30% within an hour. An
application that is structurally slower than the others is better made faster than given a wide lead, which drops it out of the shared
cache. Example: `SELECT hive.app_set_massive_sync_pacing( 'hivemind_app', 300000 );`

#### hive.app_clear_massive_sync_pacing( _context )
Clears the registration made with `hive.app_set_massive_sync_pacing`; `hived` stops pacing for the context at its next check.

#### hive.app_attach_staged_operations( _context, _first_block, _last_block )
Returns a temporary view, `pg_temp.staged_operations_<_context>`, over the operations of blocks `_first_block.._last_block` that
`hived` staged for the contexts in their massive sync (see `psql-operation-stage` in src/sql_serializer/README.md), or `NULL`: the application then
stages the range itself from `hafd.operations`, as it would without the stage. It returns `NULL` whenever a 10,000-block chunk
covering the range is missing, not loaded yet (a load is visible only once it commits), past the committed head, being dropped, or
not vouched for by `hafd.operation_stage_chunks` (truncated, or emptied by a crash); it waits for `hived` only while a release of
chunks the previous call's view reads holds that view.
The view has the columns `id`, `block_num`, `trx_in_block`, `op_pos`, `op_type_id`, `custom_json_type_id`, `body_value` and the
block's `created_at`, with the operations of every type (`hive.operation_stage_op_types()` lists them). Their rows are frozen, so reading them sets no hint bits.
Use the view in the calling transaction only: the call locks the chunks against their drop until it ends, and a chunk dropped
after that drops the view. Each call first drops the previous call's view, with the objects that depend on it. The call makes the context a consumer of the stage (`hafd.contexts.operation_stage_consumer`): until the
context is in its `live` stage, attached or detached, `hived` keeps each chunk until the context has passed it, unless the chunks
it still needs exceed `psql-operation-stage-cap-mb`, and, while it dumps a massive sync, `hive.app_next_iteration` and
`hive.app_next_block` give the context blocks only up to the last staged chunk boundary below HAF's head
(`hive.operation_stage_hold`), so that its next range is staged by the time it reads it. Until then each call also records
whether the stage covered the range in `hafd.operation_stage_attaches`, which `hived` logs as the stage's coverage. Only a role that
may act as the context's owner can call it.
Example: `SELECT hive.app_attach_staged_operations( 'hafbe_bal', 17000001, 17010000 );`

#### hive.app_state_provider_import( state_provider, context )
Imports state provider into contexts - the state provider tables are created and registered in `hafd.state_providers_registered` table.

#### hive.app_state_providers_update( _first_block, _last_block, _context )
All state provider registerd by the contexts are updated.

#### hive.hive.app_state_provider_drop( state_provider, context )
State provider become unregistered from contexts, and its tables are dropped.

#### hive.app_state_provider_drop_all( context )
All state providers become unregistered from contexts,and their tables are dropped.

#### hive.get_current_stage_name( context )
Function. Returns name  of a current context stage computed by `hive.app_next_iteration`

#### hive.app_next_iteration( _array_of_contexts, [OUT] _blocks_range, _override_max_batch INTEGER = NULL )
The procedure finds a possible range of blocks to process, decides in which stage the application will work,
and attaches or detaches the context. It issues the pending transaction commit. Contexts without
stages get `hive.default_stages()`. When the returned _blocks_range is NULL, it means that there were 
no blocks to process during the last call.

It is possible to override the batch size of blocks to process by using the parameter '_override_max_batch'.
With this parameter, the number of blocks to process in one turn will be less than or equal to the specified value.

#### hive.stage( hafd.stage_name, hafd.blocks_distance, hafd.blocks_count, _processing_alarm_threshold INTERVAL = '5 seconds' )
This function is designed to create a stage for application context in a
streamlined manner. Instead of directly creating the hafd.application_stage
type, use this function to ensure seamless migration of an application to
newer versions of the Hive Application Framework (HAF). This approach
provides better compatibility and maintainability across updates.

#### CONTEXT REWIND
Context rewind functions shall not be used by hived and apps.

##### hive.context_detach( context_name )
Detaches triggers atatched to register tables in a given context

##### hive.context_attach( context_name, block_num )
Enables triggers attached to register tables in a given context and set current context block num 

##### hive.context_create( context_name, forkid, irreversible_block )
Creates the context with controll block number on which the registered tables are working. The 'fork_id' and
'irreversible_block' are used only by app api.

##### hive.context_create( context_name )
Removes the context: removes triggers, remove hive_row id columns from registered tables, unregister all tables, removes
base table hive.<context>

##### hive.context_next_block( context_name )
Moves a context to the next available block

##### hive.context_back_from_fork( context_name, block_num )
Rewind only tables registered in given context to given block_num

##### hive.registered_table
Registers an user table in the fork system, is used by the trigger for CREATE TABLE

##### hive.create_shadow_table
Creates shadow table for given table

##### hive.attach_table( schema, table )
Enables triggers atatched to a register table.

##### hive.detach_table( schema, table )
Disables triggers attached to a register table. It is useful for processing irreversible block when forks are impossible, so we don't want to have trigger overhead for each modification of a table.

#### SHARED_LIB API

##### hive.get_impacted_accounts( operation_body )
Returns list of accounts ( their names ) impacted by the operation. 

###### hive_update.calculate_schema_hash()
Calculates hash for group of tables in hafd schema, used by hive.create_database_hash.
###### hive_update.create_database_hash()
Used in update procedure, creates database hash.

## Known Problems
1. FOREIGN KEY constraints must be DEFERRABLE, otherwise we cannot guarantee success rewinding changes - the process may temporarily violate tables constraints.
   More informations about DEFERRABLE constraint can be found in PosgreSQL documentation for [CREATE TABLE](https://www.postgresql.org/docs/10/sql-createtable.html)
   and [SET CONSTRAINTS](https://www.postgresql.org/docs/10/sql-set-constraints.html)
2. HAF apps usually are divided into two separate processes: an `indexer` which processes the block data written to the HAF database and generates auxiliary table data for the app, and an `API server` which responds to remote queries by formatting and returning the data generated by the indexer. In the case of a micro-fork, a race condition during a rewind of data is possible between the indexer and the API server. For example, the API server may make some action
   when some 'Account' exists, but the 'Account' is being removing by the micro-fork rewind code:
   ![race conditions](doc/race_conditions.png)
   In a such case as at the picture above, the server response for a query will fail. For most apps, there is an assumption that we can accept this situation, because the next query will be serviced properly. If this behavior isn't acceptable for an app, then it can make an exclusive lock on registered tables for a time of back from micro-fork, but the consequences would be dramatic, including the possibility of that a buggy HAF app might lock up the the whole HAF server.
      

    
## Other architectures which were abandoned
### C++-based extension for fork management
There was a hope that an extension written in C/C++ might be more performant and that access to a lower level of PostgreSQL could give some benefits.

The most important problem faced by the fork manager is to rewind reversible changes in a way which does not violate constraints on the app tables. The C++-based extension was implemented by encoding changed blobs of rows from the registered tables into byte arrays and saving them in a separated table in the order in which the changes occurred (actually a stack of changed rows was implemented). This extension was
implemented and then abandoned with the [commit](https://gitlab.syncad.com/hive/psql_tools/-/commit/e6ac13be5d137fe0de5d7fe916905a9b97a11bdc).

There were a few reasons to retreat from the C/C++-based fork manager extension:
1. The extension could cause a crash not only in the client connection but also in the main PostgreSQL server process (this occurred multiple times during development).
2. The documentation for PostgreSQL C interface is terse, and for some details PostgresSQL source code needed to be analyzed.
3. There was a doubt about portability of such an extension between different versions of PostgreSQL, indeed the extension was working with PostgreSQL 10, but did not work with PostgreSQL 13.
4. It turned out that it was impossible to execute some actions only with the C iterface and executing some SQL queries from the C++ code was required.
5. It turned out that the C/C++ extension was slower than the current SQL implementation in every test. The report is [here](https://gitlab.syncad.com/hive/psql_tools/-/blob/c1140df5f72a29df4d3d26d95f63e52595702c3c/doc/Performance.md)
6. The C/C++ version was more complicated than the SQL version. The implementation of rewinding reversible operations in C++ took more than 3 weeks, whereas implementation of similar functionality with SQL took a week.
   
### SQL extension with one stack of changes ( no shadow tables )
It turned out that it is impossible to implement with SQL a similar stack of changed rows as was implemented in the C++ extension.

There is no method to take and save a blob of a table's row in a generic form, so it is not possible to have a common table for all changes from different tables.

### SQL extension without events queue
When the SQL method of rewinding reversible tables was implemented (this part is now named `context_rewind`), there was a noble idea to use it for rewinding both the apps tables and the tables filled directly by hived. This would make for a relatively simple implementation of the whole extension - hived would have its tables registered in its context and in case of a fork switch, the block tables would be reverted.

Unfortunately, during analysis, it was found that this kind of architecture will require the use of locks on hived's tables to solve a race condition between reading of hived tables by the apps and modifications to those tables by hived. 

Introducing locking would make hived's operation dependent on the quality of the apps operating on the data - how fast they will commit transactions to release their locks on the data being written by hived. Moreover, the apps become dependant on each other, because one app may block hived and other apps would then not get new live blocks during the time that app blocked hived from adding new blocks.
