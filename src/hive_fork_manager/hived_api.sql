CREATE OR REPLACE FUNCTION hive.reanalyze_indexes_with_expressions()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    -- put here analyze for tables which indexes are using expressions
    -- the function is called after hfm creates/drops indexes
    -- without this statistics for expressions won't exists and planner
    -- will choose wrongly execution plans

    ANALYZE hafd.operations;
    ANALYZE hafd.account_operations;

    IF NOT hive.is_lite_mode() THEN
        ANALYZE hafd.operations_reversible;
        ANALYZE hafd.account_operations_reversible;
    END IF;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.back_from_fork( _block_num_before_fork INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __fork_id BIGINT;
BEGIN
    IF hive.is_lite_mode() THEN
        -- Use operation_id_to_block_num() directly on account_operations to avoid
        -- a JOIN to operations, which causes a sequential scan of the entire table.
        DELETE FROM hafd.account_operations
            WHERE hafd.operation_id_to_block_num(operation_id) > _block_num_before_fork;
        DELETE FROM hafd.applied_hardforks WHERE block_num > _block_num_before_fork;
        DELETE FROM hafd.operations WHERE hafd.operation_id_to_block_num(id) > _block_num_before_fork;
        DELETE FROM hafd.transactions_multisig
            USING hafd.transactions
            WHERE hafd.transactions_multisig.trx_hash = hafd.transactions.trx_hash
              AND hafd.transactions.block_num > _block_num_before_fork;
        DELETE FROM hafd.transactions WHERE block_num > _block_num_before_fork;
        UPDATE hafd.accounts SET block_num = NULL WHERE block_num > _block_num_before_fork;
        DELETE FROM hafd.blocks WHERE num > _block_num_before_fork;
        RETURN;
    END IF;

    INSERT INTO hafd.fork(block_num, time_of_fork)
    VALUES( _block_num_before_fork, LOCALTIMESTAMP );

    SELECT MAX(hf.id) INTO __fork_id FROM hafd.fork hf;
    INSERT INTO hafd.events_queue( event, block_num )
    VALUES( 'BACK_FROM_FORK', __fork_id );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.push_block(
      _block hafd.blocks
    , _transactions hafd.transactions[]
    , _signatures hafd.transactions_multisig[]
    , _operations hafd.operations[]
    , _accounts hafd.accounts[]
    , _account_operations hafd.account_operations[]
    , _applied_hardforks hafd.applied_hardforks[]
)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __fork_id BIGINT;
BEGIN
    IF hive.is_lite_mode() THEN
        PERFORM hive.push_block_lite( _block, _transactions, _signatures, _operations, _accounts, _account_operations, _applied_hardforks );
        RETURN;
    END IF;

    SELECT hf.id
    INTO __fork_id
    FROM hafd.fork hf ORDER BY hf.id DESC LIMIT 1;

    INSERT INTO hafd.events_queue( event, block_num )
        VALUES( 'NEW_BLOCK', _block.num );

    -- Wake forking apps waiting in hive.wait_for_new_block (issue #328).
    NOTIFY haf_new_block;

    INSERT INTO hafd.blocks_reversible VALUES( _block.*, __fork_id );
    INSERT INTO hafd.transactions_reversible VALUES( ( unnest( _transactions ) ).*, __fork_id );
    INSERT INTO hafd.transactions_multisig_reversible VALUES( ( unnest( _signatures ) ).*, __fork_id );
    INSERT INTO hafd.operations_reversible(id, trx_in_block, op_type_id, op_pos, body_value, custom_json_type_id, fork_id)
      SELECT id, trx_in_block, op_type_id, op_pos, body_value, custom_json_type_id, __fork_id FROM unnest( _operations );
    INSERT INTO hafd.accounts_reversible VALUES( ( unnest( _accounts ) ).*, __fork_id );
    INSERT INTO hafd.account_operations_reversible VALUES( ( unnest( _account_operations ) ).*, __fork_id );
    INSERT INTO hafd.applied_hardforks_reversible VALUES( ( unnest( _applied_hardforks ) ).*, __fork_id );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.push_block_lite(
      _block hafd.blocks
    , _transactions hafd.transactions[]
    , _signatures hafd.transactions_multisig[]
    , _operations hafd.operations[]
    , _accounts hafd.accounts[]
    , _account_operations hafd.account_operations[]
    , _applied_hardforks hafd.applied_hardforks[]
)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF EXISTS (SELECT 1 FROM hafd.blocks WHERE num = _block.num) THEN
        RETURN;
    END IF;

    INSERT INTO hafd.blocks VALUES( _block.* );
    INSERT INTO hafd.transactions VALUES( ( unnest( _transactions ) ).* );
    INSERT INTO hafd.transactions_multisig VALUES( ( unnest( _signatures ) ).* );
    INSERT INTO hafd.operations(id, trx_in_block, op_type_id, op_pos, body_value, custom_json_type_id)
      SELECT id, trx_in_block, op_type_id, op_pos, body_value, custom_json_type_id FROM unnest( _operations );
    INSERT INTO hafd.accounts VALUES( ( unnest( _accounts ) ).* )
      ON CONFLICT (id) DO UPDATE SET name = EXCLUDED.name, block_num = EXCLUDED.block_num;
    INSERT INTO hafd.account_operations VALUES( ( unnest( _account_operations ) ).* );
    INSERT INTO hafd.applied_hardforks VALUES( ( unnest( _applied_hardforks ) ).* );

    INSERT INTO hafd.events_queue( event, block_num )
    VALUES( 'NEW_IRREVERSIBLE', _block.num );

    -- Wake non-forking apps waiting in hive.wait_for_new_block (issue #328).
    NOTIFY haf_new_irreversible;

    UPDATE hafd.hive_state SET consistent_block = _block.num;

    BEGIN
        LOCK TABLE hafd.contexts_attachment IN EXCLUSIVE MODE NOWAIT;
        PERFORM hive.remove_unecessary_events( _block.num );
    EXCEPTION WHEN SQLSTATE '55P03' THEN
        -- lock_not_available
    END;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.set_irreversible( _block_num INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __irreversible_head_block hafd.blocks.num%TYPE;
BEGIN
    IF hive.is_lite_mode() THEN
        -- In lite mode, data is already in irreversible tables (inserted by push_block_lite).
        -- Just emit the event and update consistent_block.
        INSERT INTO hafd.events_queue( event, block_num )
        VALUES( 'NEW_IRREVERSIBLE', _block_num );

        -- Wake non-forking apps waiting in hive.wait_for_new_block (issue #328).
        NOTIFY haf_new_irreversible;

        UPDATE hafd.hive_state SET consistent_block = _block_num;

        BEGIN
            LOCK TABLE hafd.contexts_attachment IN EXCLUSIVE MODE NOWAIT;
            PERFORM hive.remove_unecessary_events( _block_num );
        EXCEPTION WHEN SQLSTATE '55P03' THEN
            -- lock_not_available
        END;
        RETURN;
    END IF;

    SELECT COALESCE( MAX( num ), 0 ) INTO __irreversible_head_block FROM hafd.blocks;

    IF ( _block_num < __irreversible_head_block ) THEN
        RETURN;
    END IF;

    -- copy to irreversible
    PERFORM hive.copy_blocks_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_transactions_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_operations_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_signatures_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_accounts_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_account_operations_to_irreversible( __irreversible_head_block, _block_num );
    PERFORM hive.copy_applied_hardforks_to_irreversible( __irreversible_head_block, _block_num );

    -- if we cannot get exclusive lock for contexts row then we return and will back here
    -- next time, when hived will try to remove blocks with next irreversible block
    -- the contexts are locked by the apps during attach: hive.app_context_attach
    BEGIN
        LOCK TABLE hafd.contexts_attachment IN EXCLUSIVE MODE NOWAIT;
        PERFORM hive.remove_unecessary_events( _block_num );
        -- remove unneeded blocks and events
        PERFORM hive.remove_obsolete_reversible_data( _block_num );
    EXCEPTION WHEN SQLSTATE '55P03' THEN
        -- 55P03 	lock_not_available https://www.postgresql.org/docs/current/errcodes-appendix.html
    END;


    -- application contexts will use the event to clear data in shadow tables
    INSERT INTO hafd.events_queue( event, block_num )
    VALUES( 'NEW_IRREVERSIBLE', _block_num );

    -- Wake non-forking apps waiting in hive.wait_for_new_block (issue #328).
    NOTIFY haf_new_irreversible;

    UPDATE hafd.hive_state SET consistent_block = _block_num;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.end_massive_sync( _block_num INTEGER )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    -- if we cannot get exclusive lock for contexts row then we return and will back here
    -- next time, when hived will try to remove blocks with next irreversible block
    -- the contexts are locked by the apps during attach: hive.app_context_attach
    BEGIN
     -- remove all events less than lowest context events_id
        LOCK TABLE hafd.contexts_attachment IN EXCLUSIVE MODE NOWAIT;
        PERFORM hive.remove_unecessary_events( _block_num );
        PERFORM hive.remove_obsolete_reversible_data( _block_num );
    EXCEPTION WHEN SQLSTATE '55P03' THEN
        -- 55P03 	lock_not_available https://www.postgresql.org/docs/current/errcodes-appendix.html
    END;

    INSERT INTO hafd.events_queue( event, block_num )
    VALUES ( 'MASSIVE_SYNC'::hafd.event_type, _block_num );



    UPDATE hafd.hive_state SET consistent_block = _block_num;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.set_irreversible_dirty()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    UPDATE hafd.hive_state SET is_dirty = TRUE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.set_irreversible_not_dirty()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    UPDATE hafd.hive_state SET is_dirty = FALSE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.is_interrupted_massive_sync()
    RETURNS BOOL
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    -- TRUE when a previous run dropped the hafd table indexes for massive sync and
    -- never completed the restore (context 0 rows are hived's own bookkeeping;
    -- app-registered index requests carry their app's context id and are ignored
    -- here). Blocks dumped by such a run cannot be safely extended: hived's
    -- persisted state may trail the rows already committed here, and resuming
    -- re-dumps the overlap into constraint-less tables (issue #340). An empty
    -- hafd.blocks means nothing was dumped yet, so restarting from genesis is
    -- equivalent to a fresh start and remains allowed.
    RETURN EXISTS ( SELECT 1 FROM hafd.indexes_constraints
                    WHERE 0 = ANY( contexts ) AND status <> 'created' )
       AND EXISTS ( SELECT 1 FROM hafd.blocks );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.is_irreversible_dirty()
    RETURNS BOOL
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __is_dirty BOOL := FALSE;
BEGIN
    SELECT is_dirty INTO __is_dirty FROM hafd.hive_state;
    RETURN __is_dirty;
END;
$BODY$
;

-- _policy is hived's psql-massive-index-policy:
--   'drop-all'       - drop every index and PK/UNIQUE constraint of the irreversible tables
--   'keep-monotonic' - drop only those whose hafd.indexes_constraints.massive_sync_class is 'defer'
CREATE OR REPLACE FUNCTION hive.disable_indexes_of_irreversible( _policy TEXT DEFAULT 'drop-all' )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __keep_monotonic BOOLEAN;
BEGIN
    IF _policy IS NULL OR _policy NOT IN ( 'drop-all', 'keep-monotonic' ) THEN
        RAISE EXCEPTION 'Unknown massive sync index policy: %, expected drop-all or keep-monotonic', _policy;
    END IF;
    __keep_monotonic := _policy = 'keep-monotonic';

    IF hive.is_pruning_enabled() = TRUE THEN
       RETURN;
    END IF;

    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'blocks', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'transactions', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'transactions_multisig', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'operations', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'applied_hardforks', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'accounts', __keep_monotonic );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'account_operations', __keep_monotonic );

    PERFORM hive.reanalyze_indexes_with_expressions(); --I wonder if reanalyzing is really needed when indexes are dropped
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.disable_fk_of_irreversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'hive_state' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'blocks' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'transactions' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'transactions_multisig' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'operations' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'applied_hardforks' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'accounts' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'account_operations' );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.enable_indexes_of_irreversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.restore_indexes( 'hafd.blocks' );
    PERFORM hive.restore_indexes( 'hafd.transactions' );
    PERFORM hive.restore_indexes( 'hafd.transactions_multisig' );
    PERFORM hive.restore_indexes( 'hafd.operations' );
    PERFORM hive.restore_indexes( 'hafd.applied_hardforks' );
    PERFORM hive.restore_indexes( 'hafd.accounts' );
    PERFORM hive.restore_indexes( 'hafd.account_operations' );
    PERFORM hive.restore_indexes( 'hafd.hive_state' );

    PERFORM hive.reanalyze_indexes_with_expressions();
END;
$BODY$
SET maintenance_work_mem TO '6GB';
;

-- Called by hived once a massive sync has restored the irreversible tables' indexes.
-- Bulk inserts leave these tables partly outside the visibility map and entirely unfrozen;
-- without a freeze now, each would get an anti-wraparound vacuum of the whole table later.
-- hafd.account_operations is not listed: hived freezes it synchronously after CLUSTER.
CREATE OR REPLACE FUNCTION hive.request_freeze_of_irreversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_request_table_vacuum( 'hafd', t.table_name, _kind => 'freeze' )
    FROM unnest( ARRAY[ 'operations', 'transactions', 'blocks', 'accounts', 'transactions_multisig' ] ) AS t( table_name );
END;
$BODY$
;

-- The tables hived vacuums itself during a massive sync, the VACUUM it runs on each, and its heap size in pages.
-- hafd.account_operations is not frozen: its reorder after the sync rewrites it frozen. Each partition of a partitioned
-- hafd.account_operations is listed, as only they have a heap and storage options.
CREATE OR REPLACE FUNCTION hive.massive_sync_vacuums()
    RETURNS TABLE( table_name TEXT, vacuum_cmd TEXT, heap_pages BIGINT )
    LANGUAGE sql
    VOLATILE
AS
$BODY$
    SELECT
          t.table_name
        , format( 'VACUUM (%s) hafd.%I', t.options, t.table_name )
        , pg_relation_size( format( 'hafd.%I', t.table_name )::REGCLASS ) / current_setting( 'block_size' )::BIGINT
    FROM (
        VALUES
          ( 'operations', 'FREEZE, TRUNCATE false' )
        , ( 'transactions', 'FREEZE, TRUNCATE false' )
        , ( 'blocks', 'FREEZE, TRUNCATE false' )
        UNION ALL
        SELECT c.relname::TEXT, 'TRUNCATE false' FROM hive.account_operations_leaves() l JOIN pg_class c ON c.oid = l
    ) AS t( table_name, options );
$BODY$
;

-- The sessions holding a lock on _table that ALTER TABLE ... SET/RESET ( reloption ), which takes SHARE UPDATE EXCLUSIVE,
-- waits for. Each is given by its pid, backend type, lock mode and query. NULL when there is none.
-- SECURITY DEFINER: PostgreSQL shows the backend type and query of another role's session only to a superuser or a
-- member of pg_read_all_stats, which the owner (haf_admin) is and hived's role is not.
CREATE OR REPLACE FUNCTION hive.share_update_exclusive_lock_holders( _table REGCLASS )
    RETURNS TEXT
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS
$BODY$
    SELECT string_agg( format( 'pid %s (%s, %s): %s', a.pid, a.backend_type, l.mode, a.query ), '; ' ORDER BY a.pid )
    FROM pg_locks l
    JOIN pg_stat_activity a ON a.pid = l.pid
    WHERE l.locktype = 'relation'
      AND l.database = ( SELECT d.oid FROM pg_database d WHERE d.datname = current_database() )
      AND l.relation = _table
      AND l.granted
      AND l.pid <> pg_backend_pid()
      AND l.mode IN ( 'ShareUpdateExclusiveLock', 'ShareLock', 'ShareRowExclusiveLock', 'ExclusiveLock', 'AccessExclusiveLock' );
$BODY$
;

-- Runs _alter, an ALTER TABLE of _table, unless its lock is not granted within _lock_timeout. Returns NULL when it ran,
-- otherwise leaves the table as it was and returns hive.share_update_exclusive_lock_holders( _table ), or
-- 'no session any more' when the holder ended in the meantime.
-- A running VACUUM (also an anti-wraparound autovacuum, which PostgreSQL does not cancel for a waiter), ANALYZE
-- or CREATE INDEX holds such a lock for as long as it runs.
CREATE OR REPLACE FUNCTION hive.alter_table_unless_locked( _table REGCLASS, _alter TEXT, _lock_timeout INTERVAL )
    RETURNS TEXT
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __caller_lock_timeout TEXT := current_setting( 'lock_timeout' );
BEGIN
    PERFORM set_config( 'lock_timeout', ( ceil( extract( epoch FROM _lock_timeout ) * 1000 ) )::BIGINT::TEXT, TRUE );
    EXECUTE _alter;
    PERFORM set_config( 'lock_timeout', __caller_lock_timeout, TRUE );
    RETURN NULL;
EXCEPTION WHEN lock_not_available THEN
    -- the aborted block has already reverted lock_timeout
    RETURN COALESCE( hive.share_update_exclusive_lock_holders( _table ), 'no session any more' );
END;
$BODY$
;

DROP FUNCTION IF EXISTS hive.disable_insert_autovacuum_of_irreversible();
DROP FUNCTION IF EXISTS hive.restore_insert_autovacuum_of_irreversible();

-- Called by hived when a massive sync starts, while it vacuums the tables of hive.massive_sync_vacuums itself:
-- an insert autovacuum reaches their pages only after they were written out, and writes them a second time.
-- The threshold is set apart from autovacuum_vacuum_insert_scale_factor, so restoring it brings that back unchanged.
-- Returns the tables left to insert autovacuum because their lock was not granted within _lock_timeout,
-- with the sessions that held it (hive.alter_table_unless_locked).
CREATE OR REPLACE FUNCTION hive.disable_insert_autovacuum_of_irreversible( _lock_timeout INTERVAL )
    RETURNS TABLE( locked_table TEXT, lock_holders TEXT )
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __table TEXT;
BEGIN
    FOR __table IN SELECT v.table_name FROM hive.massive_sync_vacuums() v ORDER BY v.table_name LOOP
        locked_table := format( 'hafd.%I', __table );
        lock_holders := hive.alter_table_unless_locked(
              locked_table::REGCLASS
            , format( 'ALTER TABLE %s SET ( autovacuum_vacuum_insert_threshold = -1 )', locked_table )
            , _lock_timeout
        );
        IF lock_holders IS NOT NULL THEN
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$BODY$
;

-- Called by hived when a massive sync ends and at its start, so a sync that crashed or was stopped
-- does not leave insert autovacuum off. Alters only the tables that carry the threshold
-- hive.disable_insert_autovacuum_of_irreversible sets, so with none it takes no lock.
-- Returns the tables still without insert autovacuum because their lock was not granted within _lock_timeout,
-- with the sessions that held it (hive.alter_table_unless_locked); the caller is to call it again later.
CREATE OR REPLACE FUNCTION hive.restore_insert_autovacuum_of_irreversible( _lock_timeout INTERVAL )
    RETURNS TABLE( locked_table TEXT, lock_holders TEXT )
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __table TEXT;
BEGIN
    FOR __table IN
        SELECT v.table_name
        FROM hive.massive_sync_vacuums() v
        JOIN pg_class c ON c.oid = format( 'hafd.%I', v.table_name )::REGCLASS
        WHERE c.reloptions @> ARRAY[ 'autovacuum_vacuum_insert_threshold=-1' ]
        ORDER BY v.table_name
    LOOP
        locked_table := format( 'hafd.%I', __table );
        lock_holders := hive.alter_table_unless_locked(
              locked_table::REGCLASS
            , format( 'ALTER TABLE %s RESET ( autovacuum_vacuum_insert_threshold )', locked_table )
            , _lock_timeout
        );
        IF lock_holders IS NOT NULL THEN
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.enable_fk_of_irreversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.restore_foreign_keys( 'hafd.blocks' );
    PERFORM hive.restore_foreign_keys( 'hafd.transactions' );
    PERFORM hive.restore_foreign_keys( 'hafd.transactions_multisig' );
    PERFORM hive.restore_foreign_keys( 'hafd.operations' );
    PERFORM hive.restore_foreign_keys( 'hafd.applied_hardforks' );
    PERFORM hive.restore_foreign_keys( 'hafd.hive_state' );
    PERFORM hive.restore_foreign_keys( 'hafd.accounts' );
    PERFORM hive.restore_foreign_keys( 'hafd.account_operations' );

END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.disable_indexes_of_reversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF hive.is_lite_mode() THEN
        RETURN;
    END IF;

    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'blocks_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'transactions_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'transactions_multisig_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'operations_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'applied_hardforks_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'accounts_reversible' );
    PERFORM hive.save_and_drop_foreign_keys( 'hafd', 'account_operations_reversible' );



    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'blocks_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'transactions_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'transactions_multisig_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'operations_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'applied_hardforks_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'accounts_reversible' );
    PERFORM hive.save_and_drop_indexes_constraints( 'hafd', 'account_operations_reversible' );

    PERFORM hive.reanalyze_indexes_with_expressions(); --I wonder if reanalyzing is really needed when indexes are dropped

END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.enable_indexes_of_reversible()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF hive.is_lite_mode() THEN
        RETURN;
    END IF;

    PERFORM hive.restore_indexes( 'hafd.blocks_reversible' );
    PERFORM hive.restore_indexes( 'hafd.transactions_reversible' );
    PERFORM hive.restore_indexes( 'hafd.transactions_multisig_reversible' );
    PERFORM hive.restore_indexes( 'hafd.operations_reversible' );
    PERFORM hive.restore_indexes( 'hafd.accounts_reversible' );
    PERFORM hive.restore_indexes( 'hafd.account_operations_reversible' );
    PERFORM hive.restore_indexes( 'hafd.applied_hardforks_reversible' );



    PERFORM hive.restore_foreign_keys( 'hafd.blocks_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.transactions_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.transactions_multisig_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.operations_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.accounts_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.account_operations_reversible' );
    PERFORM hive.restore_foreign_keys( 'hafd.applied_hardforks_reversible' );

    PERFORM hive.reanalyze_indexes_with_expressions();
END;
$BODY$
;



CREATE OR REPLACE FUNCTION hive.enable_lite_schema()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    SECURITY DEFINER
    SET search_path = 'hafd', 'hive', 'pg_catalog'
AS
$BODY$
DECLARE
    __max_block INTEGER;
    __already_lite BOOLEAN;
BEGIN
    __already_lite := COALESCE( ( SELECT lite_schema FROM hafd.hive_state ), FALSE );
    IF __already_lite THEN
        RETURN; -- idempotent
    END IF;

    SELECT COALESCE( MAX(num), 0 ) INTO __max_block FROM hafd.blocks;
    IF __max_block > 0 THEN
        RAISE EXCEPTION 'Cannot enable lite schema: database already has % blocks', __max_block;
    END IF;

    UPDATE hafd.hive_state SET lite_schema = TRUE;

    -- Drop FK from contexts to fork table (not needed in lite mode).
    ALTER TABLE hafd.contexts DROP CONSTRAINT IF EXISTS fk_2_hive_app_context;

    -- Keep all columns in hafd.contexts and all reversible tables (empty).
    -- Many functions and view-creation code reference these tables, and
    -- dropping them causes "relation does not exist" errors even in
    -- dynamic SQL branches that check is_forking. Keeping them empty
    -- is harmless and avoids an entire class of reference errors.

    -- Recreate global views to use only irreversible tables (simpler/faster).
    PERFORM hive.recreate_head_block_views_lite();
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.connect( _git_sha TEXT, _block_num hafd.blocks.num%TYPE, _first_block hafd.blocks.num%TYPE, _pruning integer, _lite_mode boolean DEFAULT FALSE, _lite_schema boolean DEFAULT FALSE )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __max_block hafd.blocks.num%TYPE;
    __max_irreversible_block hafd.blocks.num%TYPE;
    __last_pruning integer;
    __existing_lite_mode boolean;
    __existing_lite_schema boolean;
BEGIN
    -- Handle lite_schema: permanent, set once on fresh DB
    __existing_lite_schema := COALESCE( ( SELECT lite_schema FROM hafd.hive_state ), FALSE );
    SELECT COALESCE( MAX(num), 0 ) INTO __max_block FROM hafd.blocks;

    IF _lite_schema AND NOT __existing_lite_schema AND __max_block = 0 THEN
        PERFORM hive.enable_lite_schema();
        __existing_lite_schema := TRUE;
    ELSIF _lite_schema AND NOT __existing_lite_schema AND __max_block > 0 THEN
        RAISE EXCEPTION 'Cannot enable lite schema on database with % existing blocks', __max_block;
    END IF;

    -- Validate: lite-schema DB requires lite-mode runtime
    IF __existing_lite_schema AND NOT _lite_mode THEN
        RAISE EXCEPTION 'Cannot run full mode on a lite-schema database (reversible tables do not exist)';
    END IF;

    -- Validate lite_mode consistency: cannot switch modes on an existing DB with data
    SELECT lite_mode INTO __existing_lite_mode FROM hafd.hive_state;
    IF __max_block > 0 THEN
        ASSERT __existing_lite_mode = _lite_mode,
            format('Cannot switch lite mode: database has %s blocks and lite_mode is %s, but requested %s',
                   __max_block, __existing_lite_mode, _lite_mode);
    END IF;

    UPDATE hafd.hive_state SET lite_mode = _lite_mode;

    -- assumptions:
    -- sql-serializer WAL was replayed after (re)start
    -- at the moment of call hived finished restarting and did removing reversible data from state if it was desire
    PERFORM hive.remove_inconsistent_irreversible_data();
    SELECT MAX(num) INTO __max_block FROM hive.blocks_view;

    IF _lite_mode THEN
        -- In lite mode, clean up blocks beyond _block_num directly from irreversible tables.
        -- Use operation_id_to_block_num() directly on account_operations to avoid
        -- a JOIN to operations, which would cause a sequential scan of the entire
        -- account_operations table (no index on operation_id).
        IF __max_block > _block_num OR _block_num = 0 THEN
            RAISE LOG 'hive.connect: cleaning up blocks beyond % (max_block=%)', _block_num, __max_block;
            DELETE FROM hafd.account_operations
                WHERE hafd.operation_id_to_block_num(operation_id) > _block_num;
            DELETE FROM hafd.applied_hardforks WHERE block_num > _block_num;
            DELETE FROM hafd.operations WHERE hafd.operation_id_to_block_num(id) > _block_num;
            DELETE FROM hafd.transactions_multisig
                USING hafd.transactions
                WHERE hafd.transactions_multisig.trx_hash = hafd.transactions.trx_hash
                  AND hafd.transactions.block_num > _block_num;
            DELETE FROM hafd.transactions WHERE block_num > _block_num;
            UPDATE hafd.accounts SET block_num = NULL WHERE block_num > _block_num;
            DELETE FROM hafd.blocks WHERE num > _block_num;
        END IF;
    ELSE
        -- hived's last irreversible block is never above its head block, so irreversible
        -- data above the head means the database and the hived state do not belong together
        -- (e.g. --force-replay over a populated database). back_from_fork rewinds only
        -- reversible data, so continuing would write around the existing irreversible blocks.
        SELECT COALESCE( MAX(num), 0 ) INTO __max_irreversible_block FROM hafd.blocks;
        IF __max_irreversible_block > _block_num THEN
            RAISE EXCEPTION 'HAF database irreversible top block % is above hived head block %: the database does not match the hived state. Drop and recreate the HAF database, or restore a hived state file that matches it.',
                __max_irreversible_block, _block_num;
        END IF;

        -- Log the state for diagnostics; both HAF-ahead (reversible blocks from
        -- prior session) and HAF-behind (replay-blockchain past consistent_block)
        -- are valid scenarios handled by back_from_fork below.
        IF COALESCE(__max_block, 0) <> _block_num THEN
            RAISE LOG 'hive.connect: max_block=%, _block_num=%, _first_block=%',
                __max_block, _block_num, _first_block;
        END IF;

        -- If max_block > _block_num, we need to handle fork situation
        -- _block_num = 0 ensures at least 1 fork exists
        IF __max_block > _block_num OR _block_num = 0 THEN
            PERFORM hive.back_from_fork( _block_num );
        END IF;
    END IF;

    INSERT INTO hafd.hived_connections( block_num, git_sha, time )
    VALUES( _block_num, _git_sha, now() );

    ASSERT ( hive.is_pruning_enabled() = FALSE OR ( hive.is_pruning_enabled() = TRUE AND _pruning > 0 ) )
           , 'Cannot initialize as non‑pruned: existing database is pruned. Drop/recreate the database or run in pruned mode.';

    UPDATE hafd.hive_state
    SET pruning = _pruning;

    IF hive.is_pruning_enabled() = TRUE THEN
        -- we need to drop FK to fast remove from hafd.operations
        -- because it is impossible to back from pruned to non-pruned we do not bother with FK recreations
        ALTER TABLE hafd.account_operations DROP CONSTRAINT IF EXISTS hive_account_operations_fk_2;
    END IF;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.all_indexes_have_status(_status hafd.index_status)
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    _all_indices_have_status BOOLEAN;
    record hafd.indexes_constraints%ROWTYPE;
BEGIN
    -- Debugging: Log the current state of the indexes_constraints table
    RAISE NOTICE 'Current state of hafd.indexes_constraints:';
    FOR record IN
        SELECT * FROM hafd.indexes_constraints
    LOOP
        RAISE NOTICE 'index_constraint_name: %, table_name: %, status: %', record.index_constraint_name, record.table_name, record.status;
    END LOOP;

    SELECT bool_and(status=_status)
    INTO _all_indices_have_status
    FROM hafd.indexes_constraints;

    RETURN _all_indices_have_status;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.are_any_indexes_missing()
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __number_of_dropped_indexes INT;
BEGIN
    SELECT COUNT(*) FROM hafd.indexes_constraints
    WHERE is_index AND status = 'missing'
    INTO __number_of_dropped_indexes;
    IF ( __number_of_dropped_indexes = 0 ) THEN
        RETURN FALSE;
    ELSE
        RETURN TRUE;
    END IF;

END;
$BODY$;

-- The contexts that are finalizing their sync: flagged with hive.app_set_finalizing, or whose
-- committed stage is a massive-sync one while they are at most _head_distance blocks behind the
-- irreversible head. An application whose stage stays a massive-sync one until it has built its own
-- indexes (hivemind's MASSIVE_WITH_INDEXES) is caught by the latter. Attachment is not a condition:
-- hive.app_next_iteration keeps a context detached for as long as its stage is a massive-sync one and
-- it is behind the irreversible head; a stopped application defers a build only up to the caller's cap.
CREATE OR REPLACE FUNCTION hive.finalizing_contexts( _head_distance INTEGER )
    RETURNS TABLE( name TEXT )
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN QUERY
    SELECT ctx.name::TEXT
    FROM hafd.contexts ctx
    WHERE ctx.is_finalizing
       OR (
              (ctx.loop).current_stage IS NOT NULL
          AND (ctx.loop).current_stage != hafd.live_stage()
          AND (ctx.loop).current_stage != hafd.wait_for_haf_stage()
          AND hive.app_get_irreversible_block() - ctx.current_block_num <= _head_distance
       )
    ORDER BY ctx.name;
END;
$BODY$;

-- The contexts a massive sync leaves behind: those not in their live stage, attached or not (an application
-- detaches its context for its own massive sync), with the maximum lead each registered with
-- hive.app_set_massive_sync_pacing (NULL when not registered), the head committed by hive.end_massive_sync and the
-- last block the context may be given now: the head, or below it for a consumer the operation stage holds back
-- (hive.operation_stage_hold). A consumer past its hold, which reads beyond it on its own, gets the head. The furthest
-- behind first.
-- stage is the context's current stage (NULL before its first iteration). processing_blocks is FALSE while the context
-- is finalizing (hive.app_set_finalizing) or in a massive stage other than the one of its stages furthest from the
-- head: such a stage starts near the head, where an application restores its indexes or finalizes before it
-- processes blocks again (e.g. hivemind's MASSIVE_WITH_INDEXES), so hived does not pace the context meanwhile.
-- last_active_at is when the application last called the API that moves the context (hafd.contexts.last_active_at):
-- hived stops pacing a context for which neither it nor current_block_num changed for
-- psql-massive-sync-pacing-stall-time, as one whose application is not running, whatever its stage.
CREATE OR REPLACE FUNCTION hive.massive_sync_contexts()
    RETURNS TABLE( name TEXT, current_block_num INTEGER, max_lead_blocks INTEGER, head_block INTEGER, available_block INTEGER
                 , stage TEXT, processing_blocks BOOLEAN, last_active_at TIMESTAMP )
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN QUERY
    SELECT ctx.name::TEXT, ctx.current_block_num, NULLIF( ctx.massive_sync_max_lead, 0 ), hs.head_block
        , CASE WHEN h.hold >= ctx.current_block_num THEN h.hold ELSE hs.head_block END
        , ((ctx.loop).current_stage).name::TEXT
        , NOT ctx.is_finalizing AND NOT EXISTS (
              SELECT 1 FROM UNNEST( ctx.stages ) s
              WHERE s.min_head_block_distance > ((ctx.loop).current_stage).min_head_block_distance
          )
        , ctx.last_active_at
    FROM hafd.contexts ctx
    CROSS JOIN ( SELECT COALESCE( MAX( consistent_block ), 0 ) AS head_block FROM hafd.hive_state ) hs
    CROSS JOIN LATERAL (
        SELECT CASE WHEN ctx.operation_stage_consumer THEN LEAST( hs.head_block, hive.operation_stage_hold( ctx.current_block_num ) ) END AS hold
    ) h
    WHERE (ctx.loop).current_stage IS NULL OR (ctx.loop).current_stage != hafd.live_stage()
    ORDER BY ctx.current_block_num, ctx.name;
END;
$BODY$;

-- The contexts hived paces a massive sync for (hive.app_set_massive_sync_pacing): those of
-- hive.massive_sync_contexts() that registered a maximum lead and are processing blocks.
CREATE OR REPLACE FUNCTION hive.massive_sync_pacing_contexts()
    RETURNS TABLE( name TEXT, current_block_num INTEGER, max_lead_blocks INTEGER, head_block INTEGER )
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN QUERY
    SELECT c.name, c.current_block_num, c.max_lead_blocks, c.head_block
    FROM hive.massive_sync_contexts() c
    WHERE c.max_lead_blocks > 0 AND c.processing_blocks
    ORDER BY c.current_block_num, c.name;
END;
$BODY$;

-- The missing indexes of the irreversible tables that hived's index monitor builds with
-- CREATE INDEX CONCURRENTLY, except on a table where such a build is in progress.
-- deferred_by names the finalizing contexts (hive.finalizing_contexts) the build of a row waits for;
-- it is NULL when the build may start: no context is finalizing, or the row was registered at least
-- _max_deferral ago.
CREATE OR REPLACE FUNCTION hive.missing_index_builds( _head_distance INTEGER, _max_deferral INTERVAL )
    RETURNS TABLE( table_name TEXT, index_constraint_name TEXT, command TEXT, deferred_by TEXT[] )
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __finalizing TEXT[];
BEGIN
    SELECT array_agg( f.name ) INTO __finalizing FROM hive.finalizing_contexts( _head_distance ) f;

    RETURN QUERY
    SELECT
          ic.table_name
        , ic.index_constraint_name
        , ic.command
        , CASE WHEN ic.registered_at > now() - _max_deferral THEN __finalizing END
    FROM hafd.indexes_constraints ic
    WHERE ic.status = 'missing'
      AND ic.table_name LIKE 'hafd.%'
      AND NOT EXISTS (
          SELECT 1 FROM hafd.indexes_constraints creating
          WHERE creating.table_name = ic.table_name AND creating.status = 'creating'
      )
    ORDER BY ic.table_name, ic.index_constraint_name;
END;
$BODY$;

-- The statements, run one after another outside a transaction block, by which hived's index monitor builds the index
-- _index_constraint_name of table _table_name from its saved command _command without blocking the table's writes:
-- the command with CONCURRENTLY.
-- PostgreSQL builds no index of a partitioned table concurrently, so for the partitioned hafd.account_operations the
-- partitions' indexes are built concurrently (hive.account_operations_partition_index_commands), after dropping an
-- invalid one a failed build left, those already built skipped, and then the command attaches them on the table.
CREATE OR REPLACE FUNCTION hive.concurrent_index_build_commands( _table_name TEXT, _index_constraint_name TEXT, _command TEXT )
    RETURNS SETOF TEXT
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __partition REGCLASS;
    __index TEXT;
BEGIN
    IF _table_name <> 'hafd.account_operations' OR NOT hive.is_account_operations_partitioned()
       OR hive.account_operations_partition_index_commands( 'hafd.account_operations', _index_constraint_name, _command ) IS NULL THEN
        RETURN NEXT regexp_replace( _command, '(CREATE\s+UNIQUE\s+INDEX|CREATE\s+INDEX)', '\1 CONCURRENTLY', 'i' );
        RETURN;
    END IF;

    FOR __partition IN SELECT l FROM hive.account_operations_leaves() l LOOP
        CONTINUE WHEN hive.is_account_operations_partition_index_built( __partition, _index_constraint_name );
        __index := hive.account_operations_partition_index_name( __partition, _index_constraint_name );
        IF to_regclass( format( 'hafd.%I', __index ) ) IS NOT NULL THEN
            RETURN NEXT format( 'DROP INDEX CONCURRENTLY hafd.%I', __index );
        END IF;
        RETURN QUERY SELECT unnest( hive.account_operations_partition_index_commands( __partition, _index_constraint_name, _command, _concurrently => TRUE ) );
    END LOOP;
    RETURN NEXT _command;
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.are_indexes_restored()
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
  RETURN COALESCE(hive.all_indexes_have_status('created'), TRUE);
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.are_fk_dropped()
    RETURNS BOOL
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __a_fk_exists INTEGER;
BEGIN
    SELECT COUNT(*)
    INTO __a_fk_exists
    FROM hafd.indexes_constraints
    WHERE is_foreign_key AND status != 'missing';

    RETURN __a_fk_exists = 0;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.initialize_extension_data()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __events_id BIGINT := 0;
BEGIN
    IF EXISTS ( SELECT 1 FROM hafd.events_queue WHERE id = hive.unreachable_event_id() LIMIT 1 ) THEN
        SELECT MAX(eq.id) + 1 FROM hafd.events_queue eq WHERE eq.id != hive.unreachable_event_id() INTO __events_id;
        PERFORM SETVAL( 'hafd.events_queue_id_seq', __events_id, false );
        -- PERFORM hive_update.create_database_hash();
        RETURN;
    END IF;

    INSERT INTO hafd.hive_state VALUES(1, NULL, FALSE, 'START', 0, FALSE, FALSE) ON CONFLICT DO NOTHING;
    INSERT INTO hafd.events_queue VALUES( 0, 'NEW_IRREVERSIBLE', 0 ) ON CONFLICT DO NOTHING;
    INSERT INTO hafd.events_queue VALUES( hive.unreachable_event_id(), 'NEW_BLOCK', 2147483647 ) ON CONFLICT DO NOTHING;
    SELECT MAX(eq.id) + 1 FROM hafd.events_queue eq WHERE eq.id != hive.unreachable_event_id() INTO __events_id;
    PERFORM SETVAL( 'hafd.events_queue_id_seq', __events_id, false );

    IF NOT hive.is_lite_schema() THEN
        INSERT INTO hafd.fork(block_num, time_of_fork) VALUES( 1, '2016-03-24 16:05:00'::timestamp ) ON CONFLICT DO NOTHING;

        -- if contexts are created before starting hived
        UPDATE hafd.contexts hc
        SET fork_id = 1, events_id = 0
        FROM hafd.contexts_attachment  hac
        WHERE hac.context_id = hc.id
        AND hac.is_attached = TRUE;

        UPDATE hafd.contexts hc
        SET fork_id = 1, events_id = hive.unreachable_event_id()
        FROM hafd.contexts_attachment  hac
        WHERE hac.context_id = hc.id
        AND hac.is_attached = FALSE;
    ELSE
        -- In lite schema, just set events_id for existing contexts
        UPDATE hafd.contexts hc
        SET events_id = 0
        FROM hafd.contexts_attachment  hac
        WHERE hac.context_id = hc.id
        AND hac.is_attached = TRUE;

        UPDATE hafd.contexts hc
        SET events_id = hive.unreachable_event_id()
        FROM hafd.contexts_attachment  hac
        WHERE hac.context_id = hc.id
        AND hac.is_attached = FALSE;
    END IF;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.update_wal_sequence_number(_new_sequence_number INTEGER)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.write_ahead_log_state VALUES (1, _new_sequence_number)
    ON CONFLICT (id) DO UPDATE SET last_sequence_number_committed = _new_sequence_number WHERE hafd.write_ahead_log_state.id = 1;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.get_wal_sequence_number()
    RETURNS INTEGER
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __last_sequence_number_committed INT;
BEGIN
    SELECT last_sequence_number_committed FROM hafd.write_ahead_log_state WHERE id = 1 INTO __last_sequence_number_committed;
    return __last_sequence_number_committed;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE hive.proc_perform_dead_app_contexts_auto_detach( IN _app_timeout INTERVAL DEFAULT '4 hours'::INTERVAL )
    LANGUAGE plpgsql
AS
$BODY$
DECLARE
  __contexts hafd.context_name[];
  __ctx TEXT;
  __now TIMESTAMP WITHOUT TIME ZONE := NOW();
  __current_block_before_detach INT;
BEGIN
  IF NOT hive.is_instance_ready() THEN
    RAISE WARNING 'Skipping auto detach, because HAF is not in live mode';
    RETURN;
  END IF;

    -- first we take lock to attachment rows for only outdated contexts
    -- because we have idle_in_transaction_session_timeout = 1h, we are sure that
    -- 1) broken app transaction are closed (no locks are made by the context)
    -- 2) application is still pending and may hold locks for attachments rows
    -- ad1) detach the context, it is broken, un working application
    -- ad2) it did not commit during last 4 hours, but still executing some query
        -- stay it attached, it is possible that the app was waiting for HAF to start
        -- problem: such apps may be mixed with 1st kind apps
    -- we cannot stop here because someone holds locks, so SKIP LOCKED is used

  SELECT ARRAY_AGG(ctxs.name) INTO __contexts FROM (
    SELECT c.name
    FROM hafd.contexts c
    JOIN hafd.contexts_attachment hca ON hca.context_id = c.id
    WHERE hca.is_attached
      AND c.last_active_at < __now - _app_timeout FOR UPDATE SKIP LOCKED
  ) as ctxs;

  IF CARDINALITY(__contexts) != 0 THEN
    RAISE WARNING 'Attempting to automatically detach application contexts: %', __contexts;

    FOREACH __ctx IN ARRAY __contexts
    LOOP
      BEGIN
      RAISE WARNING 'Attempting to automatically detach application context: %', __ctx;
      SELECT hc.current_block_num INTO __current_block_before_detach
      FROM hafd.contexts hc WHERE hc.name = __ctx;
      PERFORM hive.app_context_detach(__ctx);
      -- Detach functionality is specifically designed for use within the application's main loop.
      -- It automatically steps back by one block, which is previously incremented by 'app_next_block.'
      -- This design removes from applications obligation managing the 'current_block' explicitly.
      -- However, it's crucial to note that auto-detach is initiated outside the main application loop,
      -- and as such, it must refrain from modifying the 'current_block.', otherwise
      -- it can lead to scenarios where re-attached applications will process
      -- the same block twice after being auto-detached and subsequently restarted.
      -- there is no need to update block num of applications which are using stages and new loop
      -- they have stored all information in their state and they will update attachment in the next_loop_iteration procedure
      -- the only problem is with app_next_block which is executed by the iteration, but the lock taken here
      -- on the function beginning ensures the iteration loop work consistent

      UPDATE hafd.contexts
      SET current_block_num = __current_block_before_detach
      WHERE name = __ctx AND stages IS NULL;
      RAISE WARNING 'Done automatic detaching of application context: %', __ctx;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE WARNING 'FAILED automatic detaching of application context: %', __ctx;
      END;
    END LOOP;
  END IF;
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.get_sync_state()
    RETURNS hafd.sync_state
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result hafd.sync_state;
BEGIN
    SELECT state INTO __result
    FROM hafd.hive_state;

    RETURN __result;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.set_sync_state( _new_state hafd.sync_state )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    UPDATE hafd.hive_state SET state = _new_state;
END;
$BODY$
;

DROP FUNCTION IF EXISTS hive.get_vacuum_full_commands(TEXT);
DROP FUNCTION IF EXISTS hive.get_vacuum_full_periodic_commands();

-- hafd.contexts and hafd.hive_state are left to hive.get_vacuum_periodic_commands
CREATE OR REPLACE FUNCTION hive.get_vacuum_full_prune_commands(schema_name TEXT DEFAULT 'hafd')
RETURNS SETOF TEXT
LANGUAGE sql
AS $$
    SELECT format('VACUUM FULL %I.%I;', schemaname, tablename) as vacuum_cmd
    FROM pg_tables
    WHERE schemaname = schema_name
    AND (schemaname, tablename) NOT IN (('hafd', 'contexts'), ('hafd', 'hive_state'));
$$;

-- Every application iteration updates these tiny tables, so they are vacuumed without
-- the ACCESS EXCLUSIVE lock of VACUUM FULL, which would wait for the applications' transactions.
CREATE OR REPLACE FUNCTION hive.get_vacuum_periodic_commands()
RETURNS SETOF TEXT
LANGUAGE sql
AS $$
    SELECT 'VACUUM hafd.contexts;'::text
    UNION ALL
    SELECT 'VACUUM hafd.hive_state;'::text
$$;

-- The plain VACUUM above cannot shrink hafd.contexts (vacuum_truncate=false), so hived rewrites it
-- with VACUUM FULL once it outgrows a threshold. That needs a moment when no session holds a lock on
-- the table, which applications iterating on staggered schedules never leave on their own: every
-- transaction of hive.app_next_iteration that touches hafd.contexts holds this advisory key shared
-- (hive.app_enter_contexts_gate), and hived's compaction takes it exclusively. Once the compaction
-- holds the key no iteration is running, and new ones wait until it is released.
CREATE OR REPLACE FUNCTION hive.contexts_compaction_gate_key()
RETURNS BIGINT
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT hashtext( 'hafd.contexts compaction gate' )::BIGINT;
$$;

CREATE OR REPLACE FUNCTION hive.contexts_heap_pages()
RETURNS BIGINT
LANGUAGE sql
VOLATILE
AS $$
    SELECT pg_relation_size( 'hafd.contexts' ) / current_setting( 'block_size' )::BIGINT;
$$;

-- Whether hived should compact hafd.contexts now: only while it is live, never during a replay or
-- a massive sync, and only once the heap has grown past _threshold_pages.
CREATE OR REPLACE FUNCTION hive.is_contexts_compaction_needed( _threshold_pages BIGINT )
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
AS $$
    SELECT hive.get_sync_state() = 'LIVE' AND hive.contexts_heap_pages() > _threshold_pages;
$$;
