CREATE OR REPLACE FUNCTION hive.copy_blocks_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.blocks
    SELECT
          DISTINCT ON ( hbr.num ) hbr.num
        , hbr.hash
        , hbr.prev
        , hbr.created_at
        , hbr.producer_account_id
        , hbr.transaction_merkle_root
        , hbr.extensions
        , hbr.witness_signature
        , hbr.signing_key

        , hbr.hbd_interest_rate

        , hbr.total_vesting_fund_hive
        , hbr.total_vesting_shares

        , hbr.total_reward_fund_hive
        , hbr.virtual_supply
        , hbr.current_supply
        , hbr.current_hbd_supply
        , hbr.dhf_interval_ledger

    FROM
        hafd.blocks_reversible hbr
    WHERE
        hbr.num <= _new_irreversible_block
    AND hbr.num > _head_block_of_irreversible_blocks
    ORDER BY hbr.num ASC, hbr.fork_id DESC;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.copy_transactions_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.transactions
    SELECT
          htr.block_num
        , htr.trx_in_block
        , htr.trx_hash
        , htr.ref_block_num
        , htr.ref_block_prefix
        , htr.expiration
        , htr.signature
        , htr.rc_cost
    FROM
        hafd.transactions_reversible htr
    JOIN ( SELECT
              DISTINCT ON ( hbr.num ) hbr.num
            , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                    hbr.num <= _new_irreversible_block
                AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
    ) as num_and_forks ON htr.block_num = num_and_forks.num AND htr.fork_id = num_and_forks.fork_id
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.copy_operations_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.operations
    SELECT
           hor.id
         , hor.trx_in_block
         , hor.op_type_id
         , hor.op_pos
         , hor.body_value
         , hor.custom_json_type_id
    FROM
        hafd.operations_reversible hor
        JOIN (
            SELECT
                  DISTINCT ON ( hbr.num ) hbr.num
                , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                  hbr.num <= _new_irreversible_block
              AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
        ) as num_and_forks ON hafd.operation_id_to_block_num(hor.id) = num_and_forks.num AND hor.fork_id = num_and_forks.fork_id
    ;
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.copy_applied_hardforks_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.applied_hardforks
    SELECT
           hjr.hardfork_num
         , hjr.block_num
         , hjr.hardfork_vop_id
    FROM
        hafd.applied_hardforks_reversible hjr
        JOIN (
            SELECT
                  DISTINCT ON ( hbr.num ) hbr.num
                , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                  hbr.num <= _new_irreversible_block
              AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
        ) as num_and_forks ON hjr.block_num = num_and_forks.num AND hjr.fork_id = num_and_forks.fork_id
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.copy_signatures_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.transactions_multisig
    SELECT
          tsr.trx_hash
        , tsr.signature
    FROM
        hafd.transactions_multisig_reversible tsr
        JOIN hafd.transactions_reversible htr ON htr.trx_hash = tsr.trx_hash AND htr.fork_id = tsr.fork_id
        JOIN (
            SELECT
                  DISTINCT ON ( hbr.num ) hbr.num
                , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                    hbr.num <= _new_irreversible_block
                AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
        ) as num_and_forks ON htr.block_num = num_and_forks.num AND htr.fork_id = num_and_forks.fork_id
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.copy_accounts_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.accounts
    SELECT
           har.id
         , har.name
         , har.block_num
    FROM
        hafd.accounts_reversible har
        JOIN (
            SELECT
                  DISTINCT ON ( hbr.num ) hbr.num
                , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                  hbr.num <= _new_irreversible_block
              AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
        ) as num_and_forks ON har.block_num = num_and_forks.num AND har.fork_id = num_and_forks.fork_id
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.copy_account_operations_to_irreversible(
      _head_block_of_irreversible_blocks INT
    , _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    INSERT INTO hafd.account_operations
    SELECT
           haor.account_id
         , haor.transacting_account_id
         , haor.account_op_seq_no
         , haor.operation_id
         , haor.op_type_id
    FROM
        hafd.account_operations_reversible haor
        JOIN (
            SELECT
                  DISTINCT ON ( hbr.num ) hbr.num
                , hbr.fork_id
            FROM hafd.blocks_reversible hbr
            WHERE
                hbr.num <= _new_irreversible_block
              AND hbr.num > _head_block_of_irreversible_blocks
            ORDER BY hbr.num ASC, hbr.fork_id DESC
        ) as num_and_forks ON haor.fork_id = num_and_forks.fork_id AND hafd.operation_id_to_block_num( haor.operation_id ) = num_and_forks.num
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.remove_obsolete_reversible_data( _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    -- up limit
    __max_fork_id BIGINT;
    -- down limit
    __min_ctx_fork_id BIGINT;
    __lowest_irreversible_block hafd.blocks.num%TYPE;
    __max_block_num hafd.blocks.num%TYPE;
BEGIN
    IF hive.is_lite_mode() THEN
        RETURN;
    END IF;

    __min_ctx_fork_id := hive.max_fork_id();
    __lowest_irreversible_block := hive.max_block_num();

    SELECT max(hf.id) INTO __max_fork_id
    FROM hafd.fork hf;

    -- can only delete data from  blocks and forks already
    -- consumed by all the context, pair of lowest fork id and
    -- lowest irreversible block is a upper bound of deletion

    SELECT COALESCE( min(hc.fork_id), __min_ctx_fork_id )
         , COALESCE( min(irreversible_block), __lowest_irreversible_block )
    INTO __min_ctx_fork_id, __lowest_irreversible_block
    FROM hafd.contexts hc
    JOIN hafd.contexts_attachment hca ON hca.context_id = hc.id
    WHERE hca.is_attached = TRUE
    AND hc.is_forking = TRUE;

    __max_block_num := LEAST(__lowest_irreversible_block, _new_irreversible_block);

    -- A row from an old fork is obsolete only if a later fork actually superseded it, i.e. some
    -- fork event with a higher id has its common block (hafd.fork.block_num) BELOW the row's height
    -- (the post-fork re-dump only covers blocks above the common block, and rows at or below it were
    -- never popped from hived's state).  An old-fork row at or below every later fork's common block
    -- is the only copy of that block and must be kept until it becomes irreversible (first condition),
    -- otherwise a subsequent hive.set_irreversible() finds nothing to copy and violates
    -- fk_1_hive_irreversible_data.  This can happen whenever a fork arrives while consistent_block
    -- lags behind the fork's common block.

    DELETE FROM hafd.account_operations_reversible har
    USING hafd.operations_reversible hor
    WHERE
            har.operation_id = hor.id
        AND har.fork_id = hor.fork_id
        AND ( hafd.operation_id_to_block_num(hor.id) <= __max_block_num
              OR ( hor.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
                   AND hafd.operation_id_to_block_num(hor.id) > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > hor.fork_id ) ) )
    ;

    DELETE FROM hafd.applied_hardforks_reversible hjr
    WHERE hjr.block_num <= __max_block_num
       OR ( hjr.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
            AND hjr.block_num > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > hjr.fork_id ) )
    ;

    DELETE FROM hafd.operations_reversible hor
    WHERE hafd.operation_id_to_block_num(hor.id) <= __max_block_num
       OR ( hor.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
            AND hafd.operation_id_to_block_num(hor.id) > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > hor.fork_id ) )
    ;


    DELETE FROM hafd.transactions_multisig_reversible htmr
    USING hafd.transactions_reversible htr
    WHERE
            htr.fork_id = htmr.fork_id
        AND htr.trx_hash = htmr.trx_hash
        AND ( htr.block_num <= __max_block_num
              OR ( htr.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
                   AND htr.block_num > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > htr.fork_id ) ) )
    ;

    DELETE FROM hafd.transactions_reversible htr
    WHERE  htr.block_num <= __max_block_num
       OR ( htr.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
            AND htr.block_num > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > htr.fork_id ) )
    ;

    DELETE FROM hafd.accounts_reversible har
    WHERE har.block_num <= __max_block_num
       OR ( har.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
            AND har.block_num > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > har.fork_id ) )
    ;

    DELETE FROM hafd.blocks_reversible hbr
    WHERE hbr.num <= __max_block_num
       OR ( hbr.fork_id < LEAST( __min_ctx_fork_id, __max_fork_id )
            AND hbr.num > ( SELECT MIN(hf2.block_num) FROM hafd.fork hf2 WHERE hf2.id > hbr.fork_id ) )
    ;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.remove_unecessary_events( _new_irreversible_block INT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __upper_bound_events_id BIGINT := NULL;
    __max_block_num INTEGER := NULL;
    __min_context_events_id BIGINT := NULL;
BEGIN
    SELECT consistent_block INTO __max_block_num FROM hafd.hive_state;

    -- find the upper bound of events possible to remove
    SELECT MIN(heq.id) INTO __upper_bound_events_id
    FROM hafd.events_queue heq
    WHERE heq.event != 'BACK_FROM_FORK' AND heq.block_num = ( _new_irreversible_block + 1 ); --next block after irreversible

    -- You may think that SELECT FOR UPDATE needs to be used here in USING clause
    -- but SELECT FOR UPDATE will lock hafd.contexts, so it want to acquire lock
    -- between hived and application, and if application will modify contexts and never commit (by mistake or maliciously)
    -- then hived will be locked forever
    --
    -- Important notice from the pg documentation https://www.postgresql.org/docs/current/transaction-iso.html :
    -- UPDATE, DELETE, SELECT FOR UPDATE, and SELECT FOR SHARE commands behave the same as SELECT in terms of searching
    -- for target rows: they will only find target rows that were committed as of the command start time. However, such
    -- a target row might have already been updated (or deleted or locked) by another concurrent transaction by the
    -- time it is found.
    --
    -- It means that SELECT below will return min event = 10, but in case of a bug an application
    -- context may back to event 9 and then when DELETE is being committed it will violate FK(event_queue(id)<->contexts(events_id))
    --
    -- The minimum is read once, before the DELETE: as a subquery joined to events_queue the cached generic
    -- plan re-scanned hafd.contexts, which has no index on events_id, once per events_queue row.
    -- events_id is not indexed on purpose: nearly every event updates it, and an index would make those updates non-HOT.
    SELECT MIN( hc.events_id ) INTO __min_context_events_id FROM hafd.contexts hc;

    DELETE FROM hafd.events_queue heq
    WHERE ( heq.id < __upper_bound_events_id OR __upper_bound_events_id IS NULL )  AND ( heq.id < __min_context_events_id OR __min_context_events_id IS NULL ) AND heq.id != 0 AND heq.id != hive.unreachable_event_id();

END;
$BODY$
;

-- The massive_sync_class a core index of the irreversible tables gets when it is first saved,
-- NULL for any other table.
-- 'keep': the leading key grows with the chain (block number, block or operation id, block time),
-- so hived's massive inserts append at the right edge of the btree and maintaining the index costs
-- almost nothing; these are also the indexes apps' block-range scans read. applied_hardforks is
-- kept as well: a few dozen rows ever, keyed by hardfork number and block number. So are the
-- accounts indexes: apps look accounts up by name and id on every batch they process, and the table
-- gets a row only per new account, so maintaining even its name index costs a few leaf inserts.
-- 'defer': the leading key is random with respect to insert order (transaction hash, account,
-- producer, operation type, json body), so every insert touches a random leaf.
-- Indexes this function does not know, e.g. ones an app created directly on a hafd table, are
-- deferred, except the block-number-keyed partial indexes of hive.register_op_type_partial_index.
CREATE OR REPLACE FUNCTION hive.default_massive_sync_index_class( _table_name TEXT, _index_constraint_name TEXT )
    RETURNS TEXT
    LANGUAGE sql
    IMMUTABLE
AS
$function$
SELECT CASE
    WHEN _table_name NOT IN ( 'hafd.blocks', 'hafd.transactions', 'hafd.transactions_multisig', 'hafd.operations'
                            , 'hafd.applied_hardforks', 'hafd.accounts', 'hafd.account_operations' ) THEN NULL
    WHEN ( _table_name, _index_constraint_name ) IN (
          ( 'hafd.blocks', 'pk_hive_blocks' )
        , ( 'hafd.blocks', 'hive_blocks_created_at_idx' )
        , ( 'hafd.transactions', 'hive_transactions_block_num_trx_in_block_idx' )
        , ( 'hafd.operations', 'pk_hive_operations' )
        , ( 'hafd.operations', 'hive_operations_block_num_id_idx' )
        , ( 'hafd.operations', 'hive_operations_block_num_trx_in_block_idx' )
        , ( 'hafd.applied_hardforks', 'pk_hive_applied_hardforks' )
        , ( 'hafd.applied_hardforks', 'hive_applied_hardforks_block_num_idx' )
        , ( 'hafd.accounts', 'pk_hive_accounts_id' )
        , ( 'hafd.accounts', 'uq_hive_accounst_name' )
        , ( 'hafd.accounts', 'hive_accounts_block_num_idx' )
    ) THEN 'keep'
    WHEN _table_name = 'hafd.operations' AND _index_constraint_name ~ '^hive_operations_op_types_[0-9a-f_]+_idx$' THEN 'keep'
    ELSE 'defer'
END;
$function$
;

-- Status a saved index or PK/UNIQUE constraint gets: 'created' when the massive sync keeps it
-- (it is not dropped), otherwise 'missing'.
CREATE OR REPLACE FUNCTION hive.massive_sync_index_status( _massive_sync_class TEXT, _keep_monotonic BOOLEAN )
    RETURNS hafd.index_status
    LANGUAGE sql
    IMMUTABLE
AS
$function$
SELECT CASE WHEN _keep_monotonic AND _massive_sync_class = 'keep' THEN 'created' ELSE 'missing' END::hafd.index_status;
$function$
;

-- _keep_monotonic: drop only the indexes and PK/UNIQUE constraints whose massive_sync_class is 'defer'
-- (psql-massive-index-policy=keep-monotonic); FALSE drops all of them.
CREATE OR REPLACE FUNCTION hive.save_and_drop_indexes_constraints( in _schema TEXT, in _table TEXT, in _keep_monotonic BOOLEAN DEFAULT FALSE )
    RETURNS VOID
    AS
$function$
DECLARE
    __command TEXT;
    __cursor REFCURSOR;
BEGIN
    PERFORM hive.save_and_drop_constraints( _schema, _table, _keep_monotonic );

    --LEFT JOIN is needed in situation when PRIMARY KEY exists in a `_table`.
    --A method `hive.save_and_drop_constraints` finds it, but following code finds an index related to given PK as well.
    --Since dropping/restoring PK automatically drops/restores an index, then it's better to avoid storing a record with index related to PK.
    INSERT INTO hafd.indexes_constraints( index_constraint_name, table_name, command, is_constraint, is_index, is_foreign_key, contexts, status, massive_sync_class )
    SELECT
        T.indexname
      , _schema || '.' || _table
      , T.indexdef
      , FALSE as is_constraint
      , TRUE as is_index
      , FALSE as is_foreign_key
      , ARRAY[0]
      , hive.massive_sync_index_status( hive.default_massive_sync_index_class( _schema || '.' || _table, T.indexname ), _keep_monotonic ) as status
      , hive.default_massive_sync_index_class( _schema || '.' || _table, T.indexname )
    FROM
    (
      -- an index of a partitioned table is defined ON ONLY it, which would not build its partitions' indexes
      SELECT indexname, regexp_replace( indexdef, ' ON ONLY ', ' ON ' ) AS indexdef
      FROM pg_indexes
      WHERE schemaname = _schema AND tablename = _table
    ) T LEFT JOIN hafd.indexes_constraints ic ON( T.indexname = ic.index_constraint_name )
    ON CONFLICT (index_constraint_name, table_name) DO UPDATE
    SET massive_sync_class = COALESCE( hafd.indexes_constraints.massive_sync_class, EXCLUDED.massive_sync_class )
      , status = hive.massive_sync_index_status( COALESCE( hafd.indexes_constraints.massive_sync_class, EXCLUDED.massive_sync_class ), _keep_monotonic );


    --dropping indexes; the ones still 'created' are kept by the policy
    OPEN __cursor FOR (
        SELECT ('DROP INDEX IF EXISTS '::TEXT || _schema || '.' || index_constraint_name || ';')
        FROM hafd.indexes_constraints WHERE table_name = _schema || '.' || _table AND is_index = TRUE AND status = 'missing'
    );

    LOOP
    FETCH __cursor INTO __command;
        EXIT WHEN NOT FOUND;
        EXECUTE __command;
    END LOOP;
    CLOSE __cursor;

    --dropping primary keys/unique contraints
    OPEN __cursor FOR (
        SELECT ('ALTER TABLE '::TEXT || _schema || '.' || _table || ' DROP CONSTRAINT IF EXISTS ' || index_constraint_name || ';')
        FROM hafd.indexes_constraints WHERE table_name = _schema || '.' || _table AND is_constraint = TRUE AND status = 'missing'
    );

    LOOP
    FETCH __cursor INTO __command;
        EXIT WHEN NOT FOUND;
        EXECUTE __command;
    END LOOP;
    CLOSE __cursor;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

CREATE OR REPLACE FUNCTION hive.save_and_drop_foreign_keys( in _table_schema TEXT, in _table_name TEXT )
RETURNS VOID
AS
$function$
DECLARE
    __command TEXT;
    __cursor REFCURSOR;
BEGIN
    INSERT INTO hafd.indexes_constraints( index_constraint_name, table_name, command, is_constraint, is_index, is_foreign_key, contexts, status )
    SELECT
          DISTINCT ON ( pgc.conname ) pgc.conname as constraint_name
        , _table_schema || '.' || _table_name as table_name
        , 'ALTER TABLE ' || tc.table_schema || '.' || tc.table_name || ' ADD CONSTRAINT ' || pgc.conname || ' ' || pg_get_constraintdef(pgc.oid) as command
        , FALSE as is_constraint
        , FALSE AS is_index
        , TRUE as is_foreign_key
        , ARRAY[0]
        , 'missing' as status
    FROM pg_constraint pgc
    JOIN pg_namespace nsp on nsp.oid = pgc.connamespace
    JOIN information_schema.table_constraints tc ON pgc.conname = tc.constraint_name AND nsp.nspname = tc.constraint_schema
    WHERE tc.constraint_type = 'FOREIGN KEY' AND tc.table_schema = _table_schema AND tc.table_name = _table_name
    ON CONFLICT (index_constraint_name, table_name) DO UPDATE
    SET status = 'missing';

    OPEN __cursor FOR (
        SELECT ('ALTER TABLE '::TEXT || _table_schema || '.' || _table_name || ' DROP CONSTRAINT IF EXISTS ' || index_constraint_name || ';')
        FROM hafd.indexes_constraints WHERE table_name = ( _table_schema || '.' || _table_name ) AND is_foreign_key = TRUE
    );

    LOOP
        FETCH __cursor INTO __command;
            EXIT WHEN NOT FOUND;
            EXECUTE __command;
    END LOOP;

    CLOSE __cursor;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- _keep_monotonic: see hive.save_and_drop_indexes_constraints
CREATE OR REPLACE FUNCTION hive.save_and_drop_constraints( in _table_schema TEXT, in _table_name TEXT, in _keep_monotonic BOOLEAN DEFAULT FALSE )
RETURNS VOID
AS
$function$
DECLARE
__command TEXT;
__cursor REFCURSOR;
BEGIN
    INSERT INTO hafd.indexes_constraints( index_constraint_name, table_name, command, is_constraint, is_index, is_foreign_key, contexts, status, massive_sync_class )
    SELECT
          T.constraint_name, T.table_name, T.command, T.is_constraint, FALSE AS is_index, FALSE as is_foreign_key, ARRAY[0]
        , hive.massive_sync_index_status( T.massive_sync_class, _keep_monotonic ) as status
        , T.massive_sync_class
    FROM (
        SELECT
            DISTINCT ON ( pgc.conname ) pgc.conname as constraint_name
            , _table_schema || '.' || _table_name as table_name
            , 'ALTER TABLE ' || tc.table_schema || '.' || tc.table_name || ' ADD CONSTRAINT ' || pgc.conname || ' ' || pg_get_constraintdef(pgc.oid) as command
            , tc.constraint_type = 'PRIMARY KEY' OR tc.constraint_type = 'UNIQUE' as is_constraint
            , CASE WHEN tc.constraint_type IN ( 'PRIMARY KEY', 'UNIQUE' ) THEN hive.default_massive_sync_index_class( _table_schema || '.' || _table_name, pgc.conname ) END as massive_sync_class
        FROM pg_constraint pgc
            JOIN pg_namespace nsp on nsp.oid = pgc.connamespace
            JOIN information_schema.table_constraints tc ON pgc.conname = tc.constraint_name AND nsp.nspname = tc.constraint_schema
        WHERE tc.constraint_type != 'FOREIGN KEY' AND tc.table_schema = _table_schema AND tc.table_name = _table_name
    ) T
    ON CONFLICT (index_constraint_name, table_name) DO UPDATE
    SET massive_sync_class = COALESCE( hafd.indexes_constraints.massive_sync_class, EXCLUDED.massive_sync_class )
      , status = hive.massive_sync_index_status( COALESCE( hafd.indexes_constraints.massive_sync_class, EXCLUDED.massive_sync_class ), _keep_monotonic );

    OPEN __cursor FOR (
            SELECT ('ALTER TABLE '::TEXT || _table_schema || '.' || _table_name || ' DROP CONSTRAINT IF EXISTS ' || index_constraint_name || ';')
            FROM hafd.indexes_constraints WHERE table_name = ( _table_schema || '.' || _table_name ) AND is_foreign_key = TRUE
        );

        LOOP
    FETCH __cursor INTO __command;
                EXIT WHEN NOT FOUND;
                EXECUTE __command;
    END LOOP;

        CLOSE __cursor;
    END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- The saved command of hive_account_operations_uq1 when it is 'missing', NULL otherwise.
CREATE OR REPLACE FUNCTION hive.missing_account_operations_cluster_index()
RETURNS TEXT
AS
$function$
  SELECT command FROM hafd.indexes_constraints
  WHERE table_name = 'hafd.account_operations' AND
        index_constraint_name = 'hive_account_operations_uq1' AND
        status = 'missing' LIMIT 1;
$function$
LANGUAGE sql STABLE
;

-- Builds hive_account_operations_uq1 when it is missing and leaves it 'creating' until
-- hive.cluster_account_operations marks it 'created': a restore interrupted between the two then
-- drops the index and builds it again, so the table is not left unclustered.
-- Returns TRUE when the index was built.
CREATE OR REPLACE FUNCTION hive.restore_account_operations_cluster_index()
RETURNS BOOLEAN
AS
$function$
DECLARE
  __command TEXT := hive.missing_account_operations_cluster_index();
BEGIN
  IF __command IS NULL THEN
    RETURN FALSE;
  END IF;

  RAISE NOTICE 'Cluster index dropped, restoring it before other indexes for faster clustering';
  UPDATE hafd.indexes_constraints SET status = 'creating' WHERE command = __command;
  IF hive.is_account_operations_partitioned() THEN
    PERFORM hive.restore_account_operations_partition_indexes( 'hive_account_operations_uq1', __command );
  END IF;
  EXECUTE __command;
  RETURN TRUE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- A partitioned table is clustered partition by partition, each on its own index of hive_account_operations_uq1,
-- which becomes its clustering index: the table has none, and its CLUSTER cannot run in a transaction block.
CREATE OR REPLACE FUNCTION hive.cluster_account_operations()
RETURNS VOID
AS
$function$
DECLARE
  __partition REGCLASS;
  __index TEXT;
BEGIN
  RAISE NOTICE 'Clustering hafd.account_operations, this takes a while...';
  IF hive.is_account_operations_partitioned() THEN
    FOR __partition, __index IN
      SELECT pi.indrelid::REGCLASS, c.relname
      FROM pg_inherits i JOIN pg_index pi ON pi.indexrelid = i.inhrelid JOIN pg_class c ON c.oid = i.inhrelid
      WHERE i.inhparent = 'hafd.hive_account_operations_uq1'::regclass
      ORDER BY pi.indrelid::REGCLASS::TEXT
    LOOP
      EXECUTE format( 'CLUSTER %s USING %I', __partition, __index );
      PERFORM hive.record_account_operations_partition_order(
          __partition, hive.account_operations_partition_inserts( __partition )
        , ( SELECT GREATEST( reltuples, 0 )::BIGINT FROM pg_class WHERE oid = __partition ) );
    END LOOP;
  ELSE
    CLUSTER hafd.account_operations using hive_account_operations_uq1;
  END IF;
  UPDATE hafd.indexes_constraints SET status = 'created'
  WHERE table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1';
END;
$function$
LANGUAGE plpgsql VOLATILE
;

CREATE OR REPLACE FUNCTION hive.recluster_account_operations_if_index_dropped()
RETURNS VOID
AS
$function$
BEGIN
  IF hive.restore_account_operations_cluster_index() THEN
    PERFORM hive.cluster_account_operations();
  END IF;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Whether hafd.account_operations is partitioned by account_id ranges, as a database created since it is has it.
-- A database created before keeps its plain table, which the reorder copies its sorted ranges back into.
CREATE OR REPLACE FUNCTION hive.is_account_operations_partitioned()
RETURNS BOOLEAN
AS
$function$
  SELECT relkind = 'p' FROM pg_class WHERE oid = 'hafd.account_operations'::regclass;
$function$
LANGUAGE sql STABLE
;

-- Whether hafd.account_operations keeps its foreign keys on a server of version _server_version_num, the current one
-- by default. Below PostgreSQL 18 a partitioned table takes no NOT VALID foreign key, and a validated one would be checked
-- by a scan of the whole table each time it is added again (after a massive sync, after a partition swap), so there the
-- partitioned table has none: its saved foreign keys are not restored, and those a swap drops are not added again.
CREATE OR REPLACE FUNCTION hive.account_operations_keeps_foreign_keys( _server_version_num INTEGER DEFAULT current_setting( 'server_version_num' )::INTEGER )
RETURNS BOOLEAN
AS
$function$
  SELECT _server_version_num >= 180000 OR NOT hive.is_account_operations_partitioned();
$function$
LANGUAGE sql STABLE
;

-- The tables that hold the rows of hafd.account_operations, by name: its partitions, or the table itself when it is
-- not partitioned. Read from the catalog, without locking them: pg_partition_tree would lock each until the caller's
-- transaction ends, so that sessions which each lock a partition of their own for an index build would deadlock.
-- The partitions are not partitioned themselves.
CREATE OR REPLACE FUNCTION hive.account_operations_leaves()
RETURNS SETOF REGCLASS
AS
$function$
  SELECT l.relid FROM (
    SELECT inhrelid::REGCLASS AS relid FROM pg_inherits WHERE inhparent = 'hafd.account_operations'::regclass
    UNION ALL
    SELECT 'hafd.account_operations'::regclass WHERE NOT hive.is_account_operations_partitioned()
  ) l
  ORDER BY l.relid::TEXT;
$function$
LANGUAGE sql STABLE
;

-- The size of hafd.account_operations in pages, of its partitions together.
CREATE OR REPLACE FUNCTION hive.account_operations_pages()
RETURNS BIGINT
AS
$function$
  SELECT COALESCE( sum( pg_relation_size( l ) ), 0 )::BIGINT / current_setting( 'block_size' )::BIGINT
  FROM hive.account_operations_leaves() l;
$function$
LANGUAGE sql STABLE
;

-- The name of the index of partition _partition of hafd.account_operations that the index or PK/UNIQUE constraint
-- _index_constraint_name of the table attaches: the index's name, cut to fit, and the partition's past 'account_operations_'.
CREATE OR REPLACE FUNCTION hive.account_operations_partition_index_name( _partition REGCLASS, _index_constraint_name TEXT )
RETURNS TEXT
AS
$function$
  SELECT left( _index_constraint_name, 62 - length( p.suffix ) ) || '_' || p.suffix
  FROM ( SELECT regexp_replace( relname, '^account_operations_', '' ) AS suffix FROM pg_class WHERE oid = _partition ) p;
$function$
LANGUAGE sql STABLE
;

-- The statements that build, on partition _partition of hafd.account_operations, the index named by
-- hive.account_operations_partition_index_name that _command, the saved command of the table's index or PK/UNIQUE
-- constraint _index_constraint_name, attaches instead of building it once each partition has one: a CREATE INDEX for
-- an index; for a constraint, a CREATE UNIQUE INDEX and an ADD CONSTRAINT ... USING INDEX of the partition, since
-- ADD CONSTRAINT on a partitioned table attaches its partitions' constraints but builds an index beside a bare one.
-- _concurrently builds the index CONCURRENTLY. NULL when _command is neither, so that it is built on the table alone.
CREATE OR REPLACE FUNCTION hive.account_operations_partition_index_commands( _partition REGCLASS, _index_constraint_name TEXT, _command TEXT, _concurrently BOOLEAN DEFAULT FALSE )
RETURNS TEXT[]
AS
$function$
DECLARE
  __name TEXT := hive.account_operations_partition_index_name( _partition, _index_constraint_name );
  __concurrently TEXT := CASE WHEN _concurrently THEN 'CONCURRENTLY ' ELSE '' END;
  __parts TEXT[];
BEGIN
  __parts := regexp_match( _command, '^ALTER TABLE \S+ ADD CONSTRAINT \S+ (PRIMARY KEY|UNIQUE) (\([^()]*\)(?: INCLUDE \([^()]*\))?)$' );
  IF __parts IS NOT NULL THEN
    RETURN ARRAY[ format( 'CREATE UNIQUE INDEX %s%I ON %s %s', __concurrently, __name, _partition, __parts[2] )
                , format( 'ALTER TABLE %s ADD CONSTRAINT %I %s USING INDEX %I', _partition, __name, __parts[1], __name ) ];
  END IF;
  __parts := regexp_match( _command, '^\s*(CREATE\s+(?:UNIQUE\s+)?INDEX)\s+(?:IF\s+NOT\s+EXISTS\s+)?\S+\s+ON\s+(?:ONLY\s+)?[\w."]+\s*(.*)$', 'i' );
  IF __parts IS NOT NULL THEN
    RETURN ARRAY[ format( '%s %s%I ON %s %s', __parts[1], __concurrently, __name, _partition, __parts[2] ) ];
  END IF;
  RETURN NULL;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Whether partition _partition of hafd.account_operations has a valid index named by hive.account_operations_partition_index_name.
CREATE OR REPLACE FUNCTION hive.is_account_operations_partition_index_built( _partition REGCLASS, _index_constraint_name TEXT )
RETURNS BOOLEAN
AS
$function$
  SELECT EXISTS( SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                 WHERE i.indrelid = _partition AND i.indisvalid AND c.relnamespace = 'hafd'::regnamespace
                   AND c.relname = hive.account_operations_partition_index_name( _partition, _index_constraint_name ) );
$function$
LANGUAGE sql STABLE
;

-- Whether running the saved command of the index or PK/UNIQUE constraint _index_constraint_name on the partitioned
-- hafd.account_operations only attaches its partitions' indexes: each partition has one
-- (hive.is_account_operations_partition_index_built), or the command is not built per partition at all.
CREATE OR REPLACE FUNCTION hive.are_account_operations_partition_indexes_built( _index_constraint_name TEXT )
RETURNS BOOLEAN
AS
$function$
  SELECT NOT EXISTS(
    SELECT 1 FROM hafd.indexes_constraints ic, hive.account_operations_leaves() l
    WHERE ic.table_name = 'hafd.account_operations' AND ic.index_constraint_name = _index_constraint_name
      AND hive.account_operations_partition_index_commands( l, ic.index_constraint_name, ic.command ) IS NOT NULL
      AND NOT hive.is_account_operations_partition_index_built( l, ic.index_constraint_name ) );
$function$
LANGUAGE sql STABLE
;

-- Builds, one after another in the caller's transaction, the indexes of the partitions of the partitioned
-- hafd.account_operations that the saved command _command of its index or PK/UNIQUE constraint _index_constraint_name
-- attaches and that are not built yet (hive.account_operations_partition_index_commands), so that the command, run
-- next, only attaches them, and they are named as those built in parallel are.
CREATE OR REPLACE FUNCTION hive.restore_account_operations_partition_indexes( _index_constraint_name TEXT, _command TEXT )
RETURNS VOID
AS
$function$
DECLARE
  __partition REGCLASS;
  __statement TEXT;
BEGIN
  FOR __partition IN SELECT l FROM hive.account_operations_leaves() l LOOP
    CONTINUE WHEN hive.is_account_operations_partition_index_built( __partition, _index_constraint_name );
    FOR __statement IN SELECT unnest( hive.account_operations_partition_index_commands( __partition, _index_constraint_name, _command ) ) LOOP
      EXECUTE __statement;
    END LOOP;
  END LOOP;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Whether the partitions of the partitioned hafd.account_operations may get their indexes of the index or PK/UNIQUE
-- constraint _index_constraint_name built (hive.restore_next_account_operations_partition_index): those of
-- hive_account_operations_uq1 while hive.proc_restore_indexes builds it on the table it reordered
-- (hive.is_account_operations_cluster_index_building), the others once hive_account_operations_uq1 is attached, since
-- attaching it locks every partition, which their builds would hold back.
CREATE OR REPLACE FUNCTION hive.is_account_operations_partition_index_ready( _index_constraint_name TEXT )
RETURNS BOOLEAN
AS
$function$
  SELECT CASE WHEN _index_constraint_name = 'hive_account_operations_uq1' THEN hive.is_account_operations_cluster_index_building()
              ELSE NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                               WHERE table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1'
                                 AND status IN ( 'missing', 'creating' ) )
         END;
$function$
LANGUAGE sql STABLE
;

-- Claims the build of an index of a partition of the partitioned hafd.account_operations that no session is doing, of
-- a 'missing' index or PK/UNIQUE constraint of the table that hive.is_account_operations_partition_index_ready, and does
-- it in the caller's transaction, which commits next (hive.account_operations_partition_index_commands): those of the
-- constraints first, then in hive.index_restore_order, the largest partitions first. A partition's
-- hive_account_operations_uq1 index is marked its clustering index, for CLUSTER of the partition. Once each partition
-- has its index, hive.restore_next_index runs the command on the table, which only attaches them. Returns FALSE when
-- there is no build to claim.
CREATE OR REPLACE FUNCTION hive.restore_next_account_operations_partition_index()
RETURNS BOOLEAN
AS
$function$
DECLARE
  __name TEXT;
  __command TEXT;
  __partition REGCLASS;
  __commands TEXT[];
  __statement TEXT;
  __start_time TIMESTAMP;
BEGIN
  FOR __name, __command IN
    SELECT ic.index_constraint_name, ic.command FROM hafd.indexes_constraints ic
    WHERE ic.table_name = 'hafd.account_operations' AND NOT ic.is_foreign_key AND ic.status = 'missing'
      AND ( ic.is_constraint OR ic.is_index ) AND hive.is_account_operations_partition_index_ready( ic.index_constraint_name )
    ORDER BY NOT ic.is_constraint, hive.index_restore_order( ic.table_name, ic.command ), ic.index_constraint_name
  LOOP
    FOR __partition IN SELECT l FROM hive.account_operations_leaves() l ORDER BY pg_relation_size( l ) DESC, l::TEXT LOOP
      __commands := hive.account_operations_partition_index_commands( __partition, __name, __command );
      EXIT WHEN __commands IS NULL;
      CONTINUE WHEN hive.is_account_operations_partition_index_built( __partition, __name );
      CONTINUE WHEN NOT pg_try_advisory_xact_lock( hashtextextended( 'hive.restore_next_account_operations_partition_index '
                                                                     || hive.account_operations_partition_index_name( __partition, __name ), 0 ) );
      -- built by a session that committed it between the check and the lock; a statement of its own, which
      -- sees what committed since the check's
      CONTINUE WHEN hive.is_account_operations_partition_index_built( __partition, __name );

      RAISE NOTICE 'Restoring index % of partition %', __name, __partition;
      __start_time := clock_timestamp();
      FOREACH __statement IN ARRAY __commands LOOP
        EXECUTE __statement;
      END LOOP;
      IF __name = 'hive_account_operations_uq1' THEN
        EXECUTE format( 'ALTER TABLE %s CLUSTER ON %I', __partition, hive.account_operations_partition_index_name( __partition, __name ) );
      END IF;
      RAISE NOTICE 'Index % of partition % created in % seconds', __name, __partition, EXTRACT( EPOCH FROM clock_timestamp() - __start_time );
      RETURN TRUE;
    END LOOP;
  END LOOP;
  RETURN FALSE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- How hive.proc_restore_indexes puts hafd.account_operations in (account_id, account_op_seq_no) order,
-- from the custom setting hive.account_operations_reorder: 'rewrite' (the default, when unset) for
-- hive.proc_reorder_account_operations, 'cluster' for CLUSTER on a prebuilt hive_account_operations_uq1.
CREATE OR REPLACE FUNCTION hive.account_operations_reorder_method()
RETURNS TEXT
AS
$function$
DECLARE
  __method TEXT := COALESCE( NULLIF( current_setting( 'hive.account_operations_reorder', TRUE ), '' ), 'rewrite' );
BEGIN
  IF __method NOT IN ( 'rewrite', 'cluster' ) THEN
    RAISE EXCEPTION 'hive.account_operations_reorder must be ''rewrite'' or ''cluster'', not ''%''', __method;
  END IF;
  RETURN __method;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- How hive.proc_restore_indexes copies the sorted hafd.account_operations back into the truncated table,
-- from the custom setting hive.account_operations_copyback: 'insert' (the default, when unset) by
-- INSERT ... SELECT (hive.finish_account_operations_reorder), 'copy' by COPY ... FROM STDIN (FORMAT binary,
-- FREEZE), which writes the rows frozen and sets the visibility map of the pages it fills. COPY FREEZE must
-- be a top-level statement, so with 'copy' the procedure returns once the table is sorted and leaves the
-- copy-back to its caller (hive.start_account_operations_copyback); hived does it, and sets 'copy' for its
-- session unless the setting is set for the database or role. The partitioned table has no copy-back, its sorted
-- ranges become its partitions (hive.attach_account_operations_ranges): with 'insert' they are sorted by
-- INSERT ... SELECT, with 'copy' the procedure returns once the table is staged and leaves their sort to its caller,
-- by a COPY ... FREEZE into each range's table (hive.start_account_operations_range_copy), several at once.
CREATE OR REPLACE FUNCTION hive.account_operations_copyback_method()
RETURNS TEXT
AS
$function$
DECLARE
  __method TEXT := COALESCE( NULLIF( current_setting( 'hive.account_operations_copyback', TRUE ), '' ), 'insert' );
BEGIN
  IF __method NOT IN ( 'insert', 'copy' ) THEN
    RAISE EXCEPTION 'hive.account_operations_copyback must be ''insert'' or ''copy'', not ''%''', __method;
  END IF;
  RETURN __method;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Whether the free space of the filesystem that holds hafd.account_operations is enough for
-- hive.proc_reorder_account_operations: about twice the heap, plus a margin for the temp files of the
-- index builds running alongside it. The free space comes from hive.account_operations_reorder_free_space,
-- which hived sets from statvfs before the post-replay restore, or an operator sets for the database;
-- the space is not checked when it is unset. hive.account_operations_reorder_space_margin overrides
-- the margin, a tenth of the heap; a negative one lowers the requirement, e.g. on a compressing filesystem.
CREATE OR REPLACE FUNCTION hive.account_operations_reorder_space_suffices()
RETURNS BOOLEAN
AS
$function$
DECLARE
  __free_setting TEXT := NULLIF( current_setting( 'hive.account_operations_reorder_free_space', TRUE ), '' );
  __margin_setting TEXT := NULLIF( current_setting( 'hive.account_operations_reorder_space_margin', TRUE ), '' );
  __heap BIGINT := hive.account_operations_pages() * current_setting( 'block_size' )::BIGINT;
  __needed BIGINT;
  __free BIGINT;
BEGIN
  IF __free_setting IS NULL THEN
    RAISE NOTICE 'Not checking the free space for the rewrite of hafd.account_operations: hive.account_operations_reorder_free_space is not set';
    RETURN TRUE;
  END IF;

  __free := pg_size_bytes( __free_setting );
  __needed := 2 * __heap + COALESCE( pg_size_bytes( __margin_setting ), __heap / 10 );
  IF __needed > __free THEN
    RAISE WARNING 'The rewrite of hafd.account_operations needs about % bytes (%) but only % bytes (%) are free: reordering it by CLUSTER instead (hive.account_operations_reorder). On a compressing filesystem the table''s logical size overstates the need, lower it with hive.account_operations_reorder_space_margin'
      , __needed, pg_size_pretty( __needed ), __free, pg_size_pretty( __free );
    RETURN FALSE;
  END IF;

  RAISE NOTICE 'The rewrite of hafd.account_operations needs about % bytes (%), % bytes (%) are free: reordering it by rewrite'
    , __needed, pg_size_pretty( __needed ), __free, pg_size_pretty( __free );
  RETURN TRUE;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Drops what an interrupted hive.proc_reorder_account_operations left behind.
CREATE OR REPLACE FUNCTION hive.drop_account_operations_reorder_tables()
RETURNS VOID
AS
$function$
DECLARE
  __table TEXT;
BEGIN
  FOR __table IN
    SELECT relname FROM pg_class
    WHERE relnamespace = 'hafd'::regnamespace AND relkind IN ( 'r', 'p' ) AND NOT relispartition
      AND relname LIKE 'account\_operations\_reorder\_%'
  LOOP
    EXECUTE format( 'DROP TABLE hafd.%I', __table );
  END LOOP;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

DROP FUNCTION IF EXISTS hive.prepare_account_operations_reorder( INTEGER );

-- Prepares hive.proc_reorder_account_operations: unlogged staging partitions of hafd.account_operations,
-- each a range of account_id holding about _pages_per_step pages of rows, the bounds taken from a sample
-- of the table, and the steps of the reorder in hafd.account_operations_reorder_steps: a 'stage' step for
-- every _pages_per_step pages of the heap, of each partition of a partitioned table, and a 'sort' step for every
-- range, or with _copy a 'copy' step, which only hive.start_account_operations_range_copy claims and which needs a
-- partitioned table. The bounds of each range are recorded with its step, for the partition it becomes. Returns the
-- size of the heap in pages, for hive.finish_account_operations_reorder. The caller commits, so other sessions see the steps.
CREATE OR REPLACE FUNCTION hive.prepare_account_operations_reorder( in _pages_per_step INTEGER DEFAULT 1048576, in _copy BOOLEAN DEFAULT FALSE )
RETURNS BIGINT
AS
$function$
DECLARE
  __pages BIGINT;
  __buckets INTEGER;
  __bounds INTEGER[];
  __bucket INTEGER;
BEGIN
  IF _pages_per_step < 1 THEN
    RAISE EXCEPTION '_pages_per_step must be positive, not %', _pages_per_step;
  END IF;
  IF _copy AND NOT hive.is_account_operations_partitioned() THEN
    RAISE EXCEPTION 'The ranges of a plain hafd.account_operations are copied back, not copied into partitions';
  END IF;

  PERFORM hive.drop_account_operations_reorder_tables();
  __pages := hive.account_operations_pages();
  __buckets := GREATEST( 1, ceil( __pages::NUMERIC / _pages_per_step ) );

  -- SYSTEM sampling reads whole pages: about 10000 of them, or all of a small table
  EXECUTE format(
      'SELECT array_agg( DISTINCT bound ORDER BY bound ) FROM unnest(
         ( SELECT percentile_disc( ARRAY( SELECT generate_series( 1, %s - 1 )::FLOAT8 / %s ) ) WITHIN GROUP ( ORDER BY account_id )
           FROM hafd.account_operations TABLESAMPLE SYSTEM ( %s ) ) ) AS bound
       WHERE bound IS NOT NULL'
    , __buckets, __buckets, LEAST( 100, 100.0 * 10000 / GREATEST( __pages, 1 ) ) )
  INTO __bounds;
  __bounds := COALESCE( __bounds, '{}' );

  CREATE TABLE hafd.account_operations_reorder_staging ( LIKE hafd.account_operations ) PARTITION BY RANGE ( account_id );
  FOR __bucket IN 0 .. cardinality( __bounds ) LOOP
    EXECUTE format( 'CREATE UNLOGGED TABLE hafd.%I PARTITION OF hafd.account_operations_reorder_staging FOR VALUES FROM ( %s ) TO ( %s )'
      , 'account_operations_reorder_part_' || __bucket
      , COALESCE( __bounds[ __bucket ]::TEXT, 'MINVALUE' )
      , COALESCE( __bounds[ __bucket + 1 ]::TEXT, 'MAXVALUE' ) );
  END LOOP;

  -- arg is the first page of a 'stage' step, counted over the partitions one after another, and the range of a
  -- 'sort' or 'copy' step; a 'stage' step copies the pages from first_page of relation, a range holds the account_ids
  -- from lower_bound to below upper_bound, NULL for no bound. The 'heap' row, done from the start, holds the size of
  -- the heap in pages; hive.end_account_operations_copyback adds a 'copied' row, hive.attach_account_operations_ranges an 'attached' one
  CREATE UNLOGGED TABLE hafd.account_operations_reorder_steps (
      kind TEXT NOT NULL
    , arg BIGINT NOT NULL
    , pages BIGINT
    , rows BIGINT
    , done BOOLEAN NOT NULL DEFAULT FALSE
    , relation TEXT
    , first_page BIGINT
    , lower_bound INTEGER
    , upper_bound INTEGER
    , PRIMARY KEY ( kind, arg )
  );
  INSERT INTO hafd.account_operations_reorder_steps( kind, arg, pages, relation, first_page )
  SELECT 'stage', l.offset_pages + page, _pages_per_step, l.relation, page
  FROM (
    SELECT leaf::TEXT AS relation, pg_relation_size( leaf ) / current_setting( 'block_size' )::BIGINT AS leaf_pages
         , COALESCE( sum( pg_relation_size( leaf ) / current_setting( 'block_size' )::BIGINT )
                       OVER ( ORDER BY leaf::TEXT ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING ), 0 ) AS offset_pages
    FROM hive.account_operations_leaves() leaf
  ) l
  CROSS JOIN LATERAL generate_series( 0, l.leaf_pages - 1, _pages_per_step ) page;
  INSERT INTO hafd.account_operations_reorder_steps( kind, arg, lower_bound, upper_bound )
  SELECT CASE WHEN _copy THEN 'copy' ELSE 'sort' END, bucket, __bounds[ bucket ], __bounds[ bucket + 1 ]
  FROM generate_series( 0, cardinality( __bounds ) ) bucket;
  INSERT INTO hafd.account_operations_reorder_steps( kind, arg, pages, done ) VALUES ( 'heap', 0, __pages, TRUE );

  RETURN __pages;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Creates the table that range _arg of the prepared reorder of the partitioned hafd.account_operations is sorted into,
-- to be attached as a partition (hive.attach_account_operations_ranges), and returns its name: logged, with the
-- table's columns and NOT NULL constraints and a CHECK constraint of the range's bounds, which is checked as rows are
-- written, so that the attach finds the partition's bounds implied by it instead of scanning the table.
CREATE OR REPLACE FUNCTION hive.create_account_operations_range_table( in _arg BIGINT )
RETURNS TEXT
AS
$function$
DECLARE
  __name TEXT := 'account_operations_reorder_sorted_' || _arg;
  __bounds TEXT;
BEGIN
  SELECT COALESCE( NULLIF( concat_ws( ' AND ', 'account_id >= ' || lower_bound, 'account_id < ' || upper_bound ), '' ), 'TRUE' )
  INTO __bounds
  FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' ) AND arg = _arg;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The reorder of hafd.account_operations has no range %', _arg;
  END IF;
  EXECUTE format( 'CREATE TABLE hafd.%I ( LIKE hafd.account_operations, CONSTRAINT %I CHECK ( %s ) )', __name, __name || '_bounds', __bounds );
  RETURN format( 'hafd.%I', __name );
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Claims a step of the running hive.proc_reorder_account_operations that no session has done or is doing,
-- does it and marks it done, in the caller's transaction, which commits next. A 'stage' step copies its
-- pages of the heap into the staging partitions, a 'sort' step sorts its partition into a table of its own,
-- unlogged for a plain hafd.account_operations, which the copy-back reads, and the partition-to-be of a partitioned
-- one (hive.create_account_operations_range_table); 'sort' steps are claimed only once every 'stage' step is done,
-- in account_id order, in which the copy-back streams them. 'copy' steps are left to hive.start_account_operations_range_copy.
-- _kind, when given, limits the claim to steps of that kind. Returns FALSE when there is no step to claim: no
-- reorder runs, or each of its steps (of _kind) is done or being done.
CREATE OR REPLACE FUNCTION hive.do_account_operations_reorder_step( in _kind TEXT DEFAULT NULL )
RETURNS BOOLEAN
AS
$function$
DECLARE
  __kind TEXT;
  __arg BIGINT;
  __pages BIGINT;
  __relation TEXT;
  __first_page BIGINT;
  __rows BIGINT;
BEGIN
  BEGIN
    EXECUTE
      'SELECT kind, arg, pages, relation, first_page FROM hafd.account_operations_reorder_steps s
       WHERE NOT done AND kind IN ( ''stage'', ''sort'' ) AND kind = COALESCE( $1, kind ) AND ( kind = ''stage'' OR NOT EXISTS(
         SELECT 1 FROM hafd.account_operations_reorder_steps WHERE kind = ''stage'' AND NOT done ) )
       ORDER BY kind = ''sort'', arg LIMIT 1 FOR UPDATE OF s SKIP LOCKED'
    INTO __kind, __arg, __pages, __relation, __first_page
    USING _kind;
  EXCEPTION WHEN undefined_table THEN
    -- no reorder runs, or the one that ran has just dropped its tables
    RETURN FALSE;
  END;
  IF __kind IS NULL THEN
    RETURN FALSE;
  END IF;

  IF __kind = 'stage' THEN
    EXECUTE format( 'INSERT INTO hafd.account_operations_reorder_staging SELECT * FROM %s WHERE ctid >= $1 AND ctid < $2', __relation )
      USING format( '(%s,0)', __first_page )::TID, format( '(%s,0)', __first_page + __pages )::TID;
    GET DIAGNOSTICS __rows = ROW_COUNT;
  ELSIF hive.is_account_operations_partitioned() THEN
    EXECUTE format( 'INSERT INTO %s SELECT * FROM hafd.%I ORDER BY account_id, account_op_seq_no'
      , hive.create_account_operations_range_table( __arg ), 'account_operations_reorder_part_' || __arg );
    GET DIAGNOSTICS __rows = ROW_COUNT;
    EXECUTE format( 'DROP TABLE hafd.%I', 'account_operations_reorder_part_' || __arg );
  ELSE
    EXECUTE format( 'CREATE UNLOGGED TABLE hafd.%I AS SELECT * FROM hafd.%I ORDER BY account_id, account_op_seq_no'
      , 'account_operations_reorder_sorted_' || __arg, 'account_operations_reorder_part_' || __arg );
    GET DIAGNOSTICS __rows = ROW_COUNT;
    EXECUTE format( 'DROP TABLE hafd.%I', 'account_operations_reorder_part_' || __arg );
  END IF;

  EXECUTE 'UPDATE hafd.account_operations_reorder_steps SET done = TRUE, rows = $3 WHERE kind = $1 AND arg = $2'
    USING __kind, __arg, __rows;
  RETURN TRUE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Truncates hafd.account_operations for the copy-back of hive.proc_reorder_account_operations once each
-- of its 'stage' steps is done, i.e. the heap is no longer read, locking it until the caller's transaction
-- ends. Fails when the heap is no longer _pages pages long, i.e. it was written during the reorder.
CREATE OR REPLACE FUNCTION hive.truncate_account_operations_for_copyback( in _pages BIGINT )
RETURNS VOID
AS
$function$
BEGIN
  IF EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps WHERE kind = 'stage' AND NOT done ) THEN
    RAISE EXCEPTION 'The reorder of hafd.account_operations has staging steps that are not done';
  END IF;

  LOCK TABLE hafd.account_operations IN ACCESS EXCLUSIVE MODE;
  IF hive.account_operations_pages() IS DISTINCT FROM _pages THEN
    RAISE EXCEPTION 'hafd.account_operations changed while it was being reordered';
  END IF;
  TRUNCATE hafd.account_operations;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Fails when the _copied rows of the copy-back of hive.proc_reorder_account_operations differ from the staged ones.
CREATE OR REPLACE FUNCTION hive.check_account_operations_copyback( in _copied BIGINT )
RETURNS VOID
AS
$function$
DECLARE
  __staged BIGINT := ( SELECT COALESCE( sum( rows ), 0 ) FROM hafd.account_operations_reorder_steps WHERE kind = 'stage' );
BEGIN
  IF _copied IS DISTINCT FROM __staged THEN
    RAISE EXCEPTION 'Reordering hafd.account_operations staged % rows but copied %', __staged, _copied;
  END IF;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Ends hive.proc_reorder_account_operations once each of its steps is done: truncates hafd.account_operations
-- and appends the sorted tables to it in account_id order, a sequential copy without the sort CLUSTER does in
-- its single statement, then drops the reorder's tables. Fails when the heap is no longer _pages pages long,
-- i.e. it was written during the reorder, or when the copied row count differs from the staged one.
CREATE OR REPLACE FUNCTION hive.finish_account_operations_reorder( in _pages BIGINT )
RETURNS VOID
AS
$function$
DECLARE
  __copied BIGINT := 0;
  __rows BIGINT;
  __bucket BIGINT;
BEGIN
  IF EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps WHERE NOT done ) THEN
    RAISE EXCEPTION 'The reorder of hafd.account_operations has steps that are not done';
  END IF;
  PERFORM hive.truncate_account_operations_for_copyback( _pages );
  -- a synchronized scan could start in the middle of a sorted table
  PERFORM set_config( 'synchronize_seqscans', 'off', TRUE );
  FOR __bucket IN SELECT arg FROM hafd.account_operations_reorder_steps WHERE kind = 'sort' ORDER BY arg LOOP
    EXECUTE format( 'INSERT INTO hafd.account_operations SELECT * FROM hafd.%I', 'account_operations_reorder_sorted_' || __bucket );
    GET DIAGNOSTICS __rows = ROW_COUNT;
    __copied := __copied + __rows;
  END LOOP;
  PERFORM hive.check_account_operations_copyback( __copied );
  PERFORM hive.drop_account_operations_reorder_tables();
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- The state of the reorder of hafd.account_operations whose sort and copy-back hive.proc_restore_indexes
-- leaves to its caller (hive.account_operations_copyback_method), while the heap is unchanged and the table
-- has no index: 'sorting' once each 'stage' step is done, 'pending' once each step is done; 'copied' once
-- the caller has copied the sorted table back (hive.end_account_operations_copyback) while the heap is
-- unchanged since; NULL otherwise. Of the partitioned table, whose sorted ranges become its partitions:
-- 'staged' once each 'stage' step is done and 'sort' steps are left, 'copying' while 'copy' steps are left to the
-- caller (hive.start_account_operations_range_copy), 'sorted' once each step is done; 'attached' once the ranges
-- are its partitions (hive.attach_account_operations_ranges) and the heap is unchanged since.
CREATE OR REPLACE FUNCTION hive.account_operations_copyback_state()
RETURNS TEXT
AS
$function$
DECLARE
  __pages BIGINT := hive.account_operations_pages();
  __heap BIGINT;
  __copied BIGINT;
  __attached BIGINT;
  __stage_steps_left BOOLEAN;
  __copy_steps_left BOOLEAN;
  __steps_left BOOLEAN;
BEGIN
  BEGIN
    EXECUTE
      'SELECT max( pages ) FILTER ( WHERE kind = ''heap'' ), max( pages ) FILTER ( WHERE kind = ''copied'' )
            , max( pages ) FILTER ( WHERE kind = ''attached'' ), bool_or( NOT done ) FILTER ( WHERE kind = ''stage'' )
            , bool_or( NOT done ) FILTER ( WHERE kind = ''copy'' ), bool_or( NOT done )
       FROM hafd.account_operations_reorder_steps'
    INTO __heap, __copied, __attached, __stage_steps_left, __copy_steps_left, __steps_left;
  EXCEPTION WHEN undefined_table THEN
    RETURN NULL;
  END;

  IF __copied IS NOT NULL THEN
    RETURN CASE WHEN __copied = __pages THEN 'copied' END;
  END IF;
  IF __attached IS NOT NULL THEN
    RETURN CASE WHEN __attached = __pages THEN 'attached' END;
  END IF;
  IF __heap = __pages AND NOT COALESCE( __stage_steps_left, FALSE )
     AND NOT EXISTS( SELECT 1 FROM pg_index WHERE indrelid = 'hafd.account_operations'::regclass ) THEN
    IF hive.is_account_operations_partitioned() THEN
      RETURN CASE WHEN __copy_steps_left THEN 'copying' WHEN __steps_left THEN 'staged' ELSE 'sorted' END;
    END IF;
    RETURN CASE WHEN __steps_left THEN 'sorting' ELSE 'pending' END;
  END IF;
  RETURN NULL;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Lifts the caller's idle-in-transaction, transaction, statement and lock timeouts until its transaction ends, for a
-- copy of hafd.account_operations' sorted rows driven by the caller, which runs far longer than they are usually set to.
CREATE OR REPLACE FUNCTION hive.lift_account_operations_copy_timeouts()
RETURNS VOID
AS
$function$
BEGIN
  PERFORM set_config( 'idle_in_transaction_session_timeout', '0', TRUE );
  PERFORM set_config( 'statement_timeout', '0', TRUE );
  PERFORM set_config( 'lock_timeout', '0', TRUE );
  -- PostgreSQL 17 and later
  IF current_setting( 'transaction_timeout', TRUE ) IS NOT NULL THEN
    PERFORM set_config( 'transaction_timeout', '0', TRUE );
  END IF;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Starts the copy-back of the reorder of hafd.account_operations that hive.proc_restore_indexes left to its
-- caller: truncates the table and returns the sorted tables, in order, which the caller then streams into it,
-- in the same transaction, each by COPY hafd.account_operations FROM STDIN (FORMAT binary, FREEZE) fed from
-- COPY <sorted table> TO STDOUT (FORMAT binary) on another connection with synchronize_seqscans off, and ends
-- with hive.end_account_operations_copyback. It may start while the ranges are still sorted ('sorting'):
-- then the caller streams each sorted table once hive.is_account_operations_range_sorted, so the copy-back
-- of a range overlaps the sort of the later ones. For COPY FREEZE, it must be called by a top-level SELECT,
-- with no cursor open. Fails when the table has an index, which COPY would maintain row by row and which is
-- to be built after the copy-back, or when no reorder awaits its copy-back (hive.account_operations_copyback_state).
-- Lifts the caller's idle-in-transaction, transaction, statement and lock timeouts until its transaction ends:
-- the transaction stays idle while it waits for the sort, which takes far longer than they are usually set to.
CREATE OR REPLACE FUNCTION hive.start_account_operations_copyback()
RETURNS SETOF TEXT
AS
$function$
BEGIN
  PERFORM hive.lift_account_operations_copy_timeouts();
  IF EXISTS( SELECT 1 FROM pg_index WHERE indrelid = 'hafd.account_operations'::regclass ) THEN
    RAISE EXCEPTION 'hafd.account_operations has indexes, its copy-back must run before they are built';
  END IF;
  IF hive.account_operations_copyback_state() IS DISTINCT FROM 'pending' AND hive.account_operations_copyback_state() IS DISTINCT FROM 'sorting' THEN
    RAISE EXCEPTION 'No reorder of hafd.account_operations awaits its copy-back';
  END IF;

  PERFORM hive.truncate_account_operations_for_copyback(
    ( SELECT pages FROM hafd.account_operations_reorder_steps WHERE kind = 'heap' ) );
  RETURN QUERY
    SELECT format( 'hafd.%I', 'account_operations_reorder_sorted_' || arg )
    FROM hafd.account_operations_reorder_steps WHERE kind = 'sort' ORDER BY arg;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Whether the sorted table, one of those hive.start_account_operations_copyback returns, is sorted and
-- committed, so that the copy-back may stream it.
CREATE OR REPLACE FUNCTION hive.is_account_operations_range_sorted( in _sorted_table TEXT )
RETURNS BOOLEAN
AS
$function$
  SELECT EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps
                 WHERE kind = 'sort' AND done AND format( 'hafd.%I', 'account_operations_reorder_sorted_' || arg ) = _sorted_table );
$function$
LANGUAGE sql STABLE
;

-- Ends the copy-back that hive.start_account_operations_copyback started in the caller's transaction, in
-- which the caller copied _copied rows: fails when they differ from the staged ones or a range is not sorted, drops the sorted tables
-- and records the copy-back, so that hive.proc_restore_indexes, CALLed again, goes on without reordering.
CREATE OR REPLACE FUNCTION hive.end_account_operations_copyback( in _copied BIGINT )
RETURNS VOID
AS
$function$
DECLARE
  __bucket BIGINT;
BEGIN
  IF EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps WHERE NOT done ) THEN
    RAISE EXCEPTION 'The reorder of hafd.account_operations has steps that are not done';
  END IF;
  PERFORM hive.check_account_operations_copyback( _copied );
  FOR __bucket IN SELECT arg FROM hafd.account_operations_reorder_steps WHERE kind = 'sort' LOOP
    EXECUTE format( 'DROP TABLE hafd.%I', 'account_operations_reorder_sorted_' || __bucket );
  END LOOP;
  DROP TABLE hafd.account_operations_reorder_staging;
  INSERT INTO hafd.account_operations_reorder_steps( kind, arg, pages, rows, done )
  VALUES ( 'copied', 0, hive.account_operations_pages(), _copied, TRUE );
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Claims a 'copy' step of the reorder of the partitioned hafd.account_operations that hive.proc_restore_indexes left to
-- its caller ('copying', hive.account_operations_copyback_state) and no session is doing, and creates the table its
-- range becomes a partition from (hive.create_account_operations_range_table), in the caller's transaction. The caller
-- then fills it, in the same transaction, by COPY <target_table> FROM STDIN (FORMAT binary, FREEZE), which writes the
-- rows frozen and sets the visibility map of the pages it fills, fed from COPY ( <source_query> ) TO STDOUT
-- (FORMAT binary) on another connection, which sorts the range, and ends with hive.end_account_operations_range_copy.
-- Callers in several sessions sort several ranges at once. For COPY FREEZE, it must be called by a top-level
-- SELECT, with no cursor open. Lifts the caller's timeouts (hive.lift_account_operations_copy_timeouts).
-- Returns no row when no step is left to claim.
CREATE OR REPLACE FUNCTION hive.start_account_operations_range_copy()
RETURNS TABLE( arg BIGINT, source_query TEXT, target_table TEXT )
AS
$function$
DECLARE
  __arg BIGINT;
BEGIN
  PERFORM hive.lift_account_operations_copy_timeouts();
  BEGIN
    EXECUTE
      'SELECT arg FROM hafd.account_operations_reorder_steps s
       WHERE kind = ''copy'' AND NOT done
         AND NOT EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps WHERE kind = ''stage'' AND NOT done )
       ORDER BY arg LIMIT 1 FOR UPDATE OF s SKIP LOCKED'
    INTO __arg;
  EXCEPTION WHEN undefined_table THEN
    RETURN;
  END;
  IF __arg IS NULL THEN
    RETURN;
  END IF;

  -- created outside the block above, whose subtransaction COPY FREEZE would not count as the caller's transaction
  target_table := hive.create_account_operations_range_table( __arg );
  arg := __arg;
  source_query := format( 'SELECT * FROM hafd.%I ORDER BY account_id, account_op_seq_no', 'account_operations_reorder_part_' || __arg );
  RETURN NEXT;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Ends the copy of range _arg that hive.start_account_operations_range_copy started in the caller's transaction, in
-- which the caller copied _copied rows: marks its step done and drops the staged range. The rows of every range are
-- checked against the staged ones when they are attached.
CREATE OR REPLACE FUNCTION hive.end_account_operations_range_copy( in _arg BIGINT, in _copied BIGINT )
RETURNS VOID
AS
$function$
BEGIN
  UPDATE hafd.account_operations_reorder_steps SET done = TRUE, rows = _copied WHERE kind = 'copy' AND arg = _arg AND NOT done;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The reorder of hafd.account_operations has no range % left to copy', _arg;
  END IF;
  EXECUTE format( 'DROP TABLE hafd.%I', 'account_operations_reorder_part_' || _arg );
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Ends the reorder of the partitioned hafd.account_operations once each of its steps is done ('sorted',
-- hive.account_operations_copyback_state), in the caller's transaction: drops the table's partitions and empties its
-- default one, attaches the sorted ranges as its partitions instead, each from its lower to its upper bound (MINVALUE
-- and MAXVALUE at the ends, so that the partitions cover every account_id, a new account's included), named
-- account_operations_p<range>, with the default partition's owner and storage options, and records it ('attached'), so
-- that hive.proc_restore_indexes, CALLed again, goes on with the indexes without reordering. Each attach is a catalog
-- change: the range's CHECK constraint implies its bounds, and the table has no index or foreign key to build or
-- check on it, which is checked, as are the heap, unchanged since the reorder started, and the rows, those staged.
CREATE OR REPLACE FUNCTION hive.attach_account_operations_ranges()
RETURNS VOID
AS
$function$
DECLARE
  __default REGCLASS := ( SELECT partdefid::REGCLASS FROM pg_partitioned_table WHERE partrelid = 'hafd.account_operations'::regclass AND partdefid <> 0 );
  __owner TEXT := ( SELECT pg_get_userbyid( relowner ) FROM pg_class WHERE oid = 'hafd.account_operations'::regclass );
  __options TEXT[];
  __leaf REGCLASS;
  __range RECORD;
  __sorted TEXT;
  __start_time TIMESTAMP := clock_timestamp();
BEGIN
  IF hive.account_operations_copyback_state() IS DISTINCT FROM 'sorted' THEN
    RAISE EXCEPTION 'No sorted ranges of hafd.account_operations await their attach (state %)', COALESCE( hive.account_operations_copyback_state(), 'none' );
  END IF;
  IF __default IS NULL THEN
    RAISE EXCEPTION 'hafd.account_operations has no default partition';
  END IF;
  IF EXISTS( SELECT 1 FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' ) THEN
    RAISE EXCEPTION 'hafd.account_operations has foreign keys, which attaching a partition checks by scanning it: attach its ranges before they are added';
  END IF;
  PERFORM hive.check_account_operations_copyback(
    ( SELECT COALESCE( sum( rows ), 0 )::BIGINT FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' ) ) );

  LOCK TABLE hafd.account_operations IN ACCESS EXCLUSIVE MODE;
  -- the state, read again under the lock: no session wrote the table since
  IF hive.account_operations_pages() IS DISTINCT FROM ( SELECT pages FROM hafd.account_operations_reorder_steps WHERE kind = 'heap' ) THEN
    RAISE EXCEPTION 'hafd.account_operations changed while it was being reordered';
  END IF;

  SELECT reloptions INTO __options FROM pg_class WHERE oid = __default;
  FOR __leaf IN SELECT l FROM hive.account_operations_leaves() l WHERE l <> __default LOOP
    EXECUTE format( 'DROP TABLE %s', __leaf );
  END LOOP;
  EXECUTE format( 'TRUNCATE %s', __default );

  FOR __range IN
    SELECT arg, lower_bound, upper_bound, COALESCE( rows, 0 ) AS rows FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' ) ORDER BY arg
  LOOP
    __sorted := 'account_operations_reorder_sorted_' || __range.arg;
    EXECUTE format( 'ALTER TABLE hafd.account_operations ATTACH PARTITION hafd.%I FOR VALUES FROM ( %s ) TO ( %s )'
      , __sorted, COALESCE( __range.lower_bound::TEXT, 'MINVALUE' ), COALESCE( __range.upper_bound::TEXT, 'MAXVALUE' ) );
    EXECUTE format( 'ALTER TABLE hafd.%I DROP CONSTRAINT %I', __sorted, __sorted || '_bounds' );
    EXECUTE format( 'ALTER TABLE hafd.%I RENAME TO %I', __sorted, 'account_operations_p' || __range.arg );
    EXECUTE format( 'ALTER TABLE hafd.%I OWNER TO %I', 'account_operations_p' || __range.arg, __owner );
    IF __options IS NOT NULL THEN
      EXECUTE format( 'ALTER TABLE hafd.%I SET ( %s )', 'account_operations_p' || __range.arg, array_to_string( __options, ', ' ) );
    END IF;
    -- the range's table was created and filled by its sort, so its count of inserted rows is its rows
    PERFORM hive.record_account_operations_partition_order( format( 'hafd.%I', 'account_operations_p' || __range.arg )::REGCLASS, __range.rows, __range.rows );
  END LOOP;
  PERFORM hive.track_account_operations_partitions();

  DROP TABLE hafd.account_operations_reorder_staging;
  INSERT INTO hafd.account_operations_reorder_steps( kind, arg, pages, rows, done )
  SELECT 'attached', 0, hive.account_operations_pages(), sum( rows ), TRUE
  FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' );
  RAISE NOTICE 'Attached % sorted ranges of hafd.account_operations as its partitions in % seconds'
    , ( SELECT count(*) FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' ) )
    , EXTRACT( EPOCH FROM clock_timestamp() - __start_time );
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Does the steps of _kind ('stage' or 'sort') of the prepared reorder of hafd.account_operations, committing
-- after each, and waits for those that helpers are doing, until each of them is done.
-- Must be CALLed outside a transaction block.
CREATE OR REPLACE PROCEDURE hive.proc_do_account_operations_reorder_steps( in _kind TEXT )
LANGUAGE plpgsql
AS
$procedure$
DECLARE
  __step_time TIMESTAMP := clock_timestamp();
BEGIN
  IF _kind IS DISTINCT FROM 'stage' AND _kind IS DISTINCT FROM 'sort' THEN
    RAISE EXCEPTION 'The steps of the reorder of hafd.account_operations are ''stage'' or ''sort'', not ''%''', _kind;
  END IF;

  LOOP
    IF hive.do_account_operations_reorder_step( _kind ) THEN
      COMMIT;
      CONTINUE;
    END IF;
    EXIT WHEN NOT EXISTS( SELECT 1 FROM hafd.account_operations_reorder_steps WHERE kind = _kind AND NOT done );
    -- helpers are doing the last steps
    PERFORM pg_sleep( 1 );
    COMMIT;
  END LOOP;

  IF _kind = 'stage' THEN
    RAISE NOTICE 'Staged % rows of hafd.account_operations into % account ranges in % seconds'
      , ( SELECT sum( rows ) FROM hafd.account_operations_reorder_steps WHERE kind = 'stage' )
      , ( SELECT count(*) FROM hafd.account_operations_reorder_steps WHERE kind IN ( 'sort', 'copy' ) )
      , EXTRACT( EPOCH FROM clock_timestamp() - __step_time );
  ELSE
    RAISE NOTICE 'Sorted % account ranges of hafd.account_operations in % seconds'
      , ( SELECT count(*) FROM hafd.account_operations_reorder_steps WHERE kind = 'sort' )
      , EXTRACT( EPOCH FROM clock_timestamp() - __step_time );
  END IF;
END;
$procedure$
;

-- Steps 1. and 2. of hive.proc_reorder_account_operations, committing after each step: prepares the reorder
-- (hive.prepare_account_operations_reorder), does its steps and waits for those that helpers are doing.
-- Must be CALLed outside a transaction block.
CREATE OR REPLACE PROCEDURE hive.proc_stage_and_sort_account_operations( in _pages_per_step INTEGER DEFAULT 1048576 )
LANGUAGE plpgsql
AS
$procedure$
DECLARE
  __step_time TIMESTAMP;
BEGIN
  PERFORM hive.prepare_account_operations_reorder( _pages_per_step );
  COMMIT;

  __step_time := clock_timestamp();
  CALL hive.proc_do_account_operations_reorder_steps( 'stage' );
  CALL hive.proc_do_account_operations_reorder_steps( 'sort' );
  RAISE NOTICE 'Staged and sorted % rows of hafd.account_operations in % account ranges in % seconds'
    , ( SELECT sum( rows ) FROM hafd.account_operations_reorder_steps WHERE kind = 'stage' )
    , ( SELECT count(*) FROM hafd.account_operations_reorder_steps WHERE kind = 'sort' )
    , EXTRACT( EPOCH FROM clock_timestamp() - __step_time );
END;
$procedure$
;

-- Rewrites hafd.account_operations in (account_id, account_op_seq_no) order, keeping the table
-- itself (its OID, row type, grants, views, triggers and extension membership), and commits after
-- every step but the last, so that only the last one holds back the vacuum horizon for long:
-- 1. the heap is copied, _pages_per_step pages per transaction, into unlogged staging partitions,
--    each a range of account_id (hive.prepare_account_operations_reorder);
-- 2. each partition is sorted into a table of its own, one transaction each;
-- 3. one transaction truncates hafd.account_operations and appends the sorted tables to it in
--    account_id order (hive.finish_account_operations_reorder), or, when the table is partitioned,
--    replaces its partitions by the sorted tables (hive.attach_account_operations_ranges).
-- The steps of 1. and 2. are independent of each other, so sessions running hive.proc_help_restore_indexes
-- do them alongside this one (hive.do_account_operations_reorder_step); without them, this session does all.
-- Rows written to hafd.account_operations during the run would be lost, so it must run only while
-- nothing writes the table (hived's post-replay index restore); the last step fails, rolling back,
-- when the heap grew or the copied row count differs. Whatever indexes the table has are maintained
-- by the copy. Must be CALLed outside a transaction block.
CREATE OR REPLACE PROCEDURE hive.proc_reorder_account_operations( in _pages_per_step INTEGER DEFAULT 1048576 )
LANGUAGE plpgsql
AS
$procedure$
DECLARE
  __pages BIGINT;
  __start_time TIMESTAMP := clock_timestamp();
  __step_time TIMESTAMP;
BEGIN
  RAISE NOTICE 'Reordering hafd.account_operations by (account_id, account_op_seq_no)...';
  CALL hive.proc_stage_and_sort_account_operations( _pages_per_step );

  __step_time := clock_timestamp();
  IF hive.is_account_operations_partitioned() THEN
    PERFORM hive.attach_account_operations_ranges();
    PERFORM hive.drop_account_operations_reorder_tables();
    COMMIT;
  ELSE
    __pages := ( SELECT pages FROM hafd.account_operations_reorder_steps WHERE kind = 'heap' );
    PERFORM hive.finish_account_operations_reorder( __pages );
    COMMIT;
    RAISE NOTICE 'Copied the sorted hafd.account_operations back in % seconds', EXTRACT( EPOCH FROM clock_timestamp() - __step_time );
  END IF;

  RAISE NOTICE 'Reordered hafd.account_operations in % seconds', EXTRACT( EPOCH FROM clock_timestamp() - __start_time );
END;
$procedure$
;

-- Resets the indexes and PK/UNIQUE constraints of the table stuck in 'creating' from a previous
-- interrupted run to 'missing', dropping what the interrupted build left behind
-- (e.g. the invalid index of a failed CREATE INDEX CONCURRENTLY).
CREATE OR REPLACE FUNCTION hive.reset_interrupted_index_restores( in _table_name TEXT )
RETURNS VOID
AS
$function$
DECLARE
  __name TEXT;
  __is_constraint BOOLEAN;
BEGIN
  FOR __name, __is_constraint IN
    SELECT index_constraint_name, is_constraint FROM hafd.indexes_constraints
    WHERE table_name = _table_name AND is_foreign_key = FALSE AND status = 'creating'
  LOOP
    RAISE NOTICE 'Resetting stuck index to missing: %', __name;
    IF __is_constraint THEN
      EXECUTE format('ALTER TABLE %s DROP CONSTRAINT IF EXISTS %I', _table_name, __name);
    END IF;
    EXECUTE format('DROP INDEX IF EXISTS %s.%I', split_part(_table_name, '.', 1), __name);
    UPDATE hafd.indexes_constraints SET status = 'missing'
    WHERE table_name = _table_name AND index_constraint_name = __name;
  END LOOP;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- The advisory lock that hive.restore_index holds, shared, for its transaction while it builds the index or
-- constraint _index_constraint_name of the table, by which hive.index_build_samples names the build of a session.
CREATE OR REPLACE FUNCTION hive.index_build_lock_key( in _table_name TEXT, in _index_constraint_name TEXT )
RETURNS BIGINT
AS
$function$
  SELECT hashtextextended( format( 'hive.restore_index %s %s', _table_name, _index_constraint_name ), 0 );
$function$
LANGUAGE sql IMMUTABLE
;

-- Builds one saved index or PK/UNIQUE constraint and marks it 'created'.
CREATE OR REPLACE FUNCTION hive.restore_index( in _command TEXT )
RETURNS VOID
AS
$function$
DECLARE
  __constraint TEXT[];
  __start_time TIMESTAMP;
BEGIN
  RAISE NOTICE 'Restoring index: %', _command;
  UPDATE hafd.indexes_constraints SET status = 'creating' WHERE command = _command;
  PERFORM pg_advisory_xact_lock_shared( hive.index_build_lock_key( table_name, index_constraint_name ) )
  FROM hafd.indexes_constraints WHERE command = _command;
  __start_time := clock_timestamp();
  -- ADD CONSTRAINT would hold an ACCESS EXCLUSIVE lock for the whole index build, stalling apps that
  -- read the table while the restore runs; CREATE INDEX only takes a SHARE lock, and attaching the
  -- built index is a catalog change. Constraint definitions beyond columns and INCLUDE take the plain path,
  -- as does a partitioned table, which cannot attach an index as a constraint, and whose ADD CONSTRAINT attaches
  -- the partitions' constraints hive.restore_next_account_operations_partition_index built.
  __constraint := regexp_match( _command, '^ALTER TABLE (\S+) ADD CONSTRAINT (\S+) (PRIMARY KEY|UNIQUE) (\([^()]*\)(?: INCLUDE \([^()]*\))?)$' );
  IF __constraint IS NOT NULL AND ( SELECT relkind = 'p' FROM pg_class WHERE oid = __constraint[1]::regclass ) THEN
    __constraint := NULL;
  END IF;
  IF ( SELECT table_name = 'hafd.account_operations' FROM hafd.indexes_constraints WHERE command = _command LIMIT 1 )
     AND hive.is_account_operations_partitioned() THEN
    PERFORM hive.restore_account_operations_partition_indexes(
      ( SELECT index_constraint_name FROM hafd.indexes_constraints WHERE command = _command LIMIT 1 ), _command );
  END IF;
  IF __constraint IS NULL THEN
    EXECUTE _command;
  ELSE
    EXECUTE format( 'CREATE UNIQUE INDEX %s ON %s %s', __constraint[2], __constraint[1], __constraint[4] );
    EXECUTE format( 'ALTER TABLE %s ADD CONSTRAINT %s %s USING INDEX %s', __constraint[1], __constraint[2], __constraint[3], __constraint[2] );
  END IF;
  RAISE NOTICE 'Index % created in % seconds', _command, EXTRACT(EPOCH FROM clock_timestamp() - __start_time);
  UPDATE hafd.indexes_constraints SET status = 'created' WHERE command = _command;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Claims the table's 'missing' NOT NULL constraints that no session is restoring and that
-- hive.is_index_restore_ready, and restores them together in the caller's transaction: those the table
-- still has (the massive sync saves them but does not drop them) are only marked 'created', since
-- ADD CONSTRAINT would take an ACCESS EXCLUSIVE lock, queuing the table's readers behind it, to change
-- nothing; the others are added by one ALTER TABLE, which checks all of them in one scan of the table.
-- Returns FALSE when there is no constraint to claim.
CREATE OR REPLACE FUNCTION hive.restore_not_null_constraints( in _table_name TEXT )
RETURNS BOOLEAN
AS
$function$
DECLARE
  __names TEXT[];
  __present TEXT[];
  __subcommands TEXT[];
  __statement TEXT;
  __start_time TIMESTAMP;
BEGIN
  SELECT array_agg( c.index_constraint_name )
       , array_agg( c.index_constraint_name ) FILTER ( WHERE c.present )
       , array_agg( c.parts[1] ) FILTER ( WHERE NOT c.present )
  INTO __names, __present, __subcommands
  FROM (
    SELECT ic.index_constraint_name, m.parts
         , EXISTS( SELECT 1 FROM pg_constraint pgc
                   WHERE pgc.conrelid = _table_name::regclass AND pgc.contype = 'n' AND pgc.convalidated
                     AND pgc.conname = ic.index_constraint_name AND pg_get_constraintdef( pgc.oid ) = m.parts[2] ) AS present
    FROM (
      SELECT ic.index_constraint_name, ic.command
      FROM hafd.indexes_constraints ic
      WHERE ic.table_name = _table_name AND ic.is_foreign_key = FALSE AND ic.status = 'missing' AND NOT ic.is_constraint
        AND ic.command ~ '^ALTER TABLE \S+ ADD CONSTRAINT \S+ NOT NULL \S+$'
        AND hive.is_index_restore_ready( ic.table_name, ic.index_constraint_name )
      FOR UPDATE OF ic SKIP LOCKED
    ) ic
    CROSS JOIN LATERAL regexp_match( ic.command, '^ALTER TABLE \S+ (ADD CONSTRAINT \S+ (NOT NULL \S+))$' ) AS m( parts )
  ) c;

  IF __names IS NULL THEN
    RETURN FALSE;
  END IF;

  UPDATE hafd.indexes_constraints SET status = 'creating'
  WHERE table_name = _table_name AND index_constraint_name = ANY( __names );
  IF __present IS NOT NULL THEN
    RAISE NOTICE 'NOT NULL constraints of % already in place: %', _table_name, array_to_string( __present, ', ' );
  END IF;
  IF __subcommands IS NOT NULL THEN
    __statement := format( 'ALTER TABLE %s %s', _table_name, array_to_string( __subcommands, ', ' ) );
    RAISE NOTICE 'Restoring NOT NULL constraints: %', __statement;
    __start_time := clock_timestamp();
    EXECUTE __statement;
    RAISE NOTICE 'NOT NULL constraints of % created in % seconds', _table_name, EXTRACT(EPOCH FROM clock_timestamp() - __start_time);
  END IF;
  UPDATE hafd.indexes_constraints SET status = 'created'
  WHERE table_name = _table_name AND index_constraint_name = ANY( __names );
  RETURN TRUE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Restores the table's indexes and PK/UNIQUE and NOT NULL constraints in the caller's transaction.
-- hive.proc_restore_indexes does the same, committing each statement on its own.
CREATE OR REPLACE FUNCTION hive.restore_indexes( in _table_name TEXT)
RETURNS VOID
AS
$function$
DECLARE
  __command TEXT;
BEGIN
  PERFORM hive.reset_interrupted_index_restores( _table_name );

  IF _table_name = 'hafd.account_operations' THEN
    PERFORM hive.recluster_account_operations_if_index_dropped();
  END IF;

  PERFORM hive.restore_not_null_constraints( _table_name );
  FOR __command IN
    SELECT command FROM hafd.indexes_constraints WHERE table_name = _table_name AND is_foreign_key = FALSE AND status = 'missing'
  LOOP
    PERFORM hive.restore_index( __command );
  END LOOP;

  EXECUTE format( 'ANALYZE %s',  _table_name );

  RAISE NOTICE 'Finished restoring any dropped indexes on %', _table_name;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- The session-level advisory lock that hive.proc_restore_indexes of the table holds while it runs.
CREATE OR REPLACE FUNCTION hive.index_restore_lock_key( in _table_name TEXT )
RETURNS BIGINT
AS
$function$
  SELECT hashtextextended( 'hive.proc_restore_indexes ' || _table_name, 0 );
$function$
LANGUAGE sql IMMUTABLE
;

-- One row for each index build of the table, or of one of its partitions, that runs now, as another session sees it
-- (pg_stat_progress_create_index): the backend that leads it, the index or constraint it builds when hive.restore_index
-- runs it (hive.index_build_lock_key, since its 'creating' status is not committed before the build), NULL otherwise, e.g. for a partition's index, the relation it builds the index
-- on, the phase of the build, the parallel workers that run it now, how many of its leader and workers wait for I/O,
-- and the heap blocks of the relation its scan covers and has scanned. hived samples it while it restores the table's
-- indexes and logs, for each build, the most workers it saw and the share of the samples spent in I/O waits.
-- Sees the builds of the caller's role, or of every role with pg_read_all_stats.
CREATE OR REPLACE FUNCTION hive.index_build_samples( in _table_name TEXT )
RETURNS TABLE( pid INTEGER, index_name TEXT, relation TEXT, phase TEXT, workers INTEGER, io_waits INTEGER, blocks_total BIGINT, blocks_done BIGINT )
AS
$function$
  SELECT p.pid
       , ( SELECT ic.index_constraint_name FROM hafd.indexes_constraints ic
           JOIN pg_locks l ON l.locktype = 'advisory' AND l.granted AND l.objsubid = 1 AND l.pid = p.pid AND l.database = p.datid
                          AND l.classid::BIGINT = ( hive.index_build_lock_key( ic.table_name, ic.index_constraint_name ) >> 32 ) & 4294967295
                          AND l.objid::BIGINT = hive.index_build_lock_key( ic.table_name, ic.index_constraint_name ) & 4294967295
           WHERE ic.table_name = _table_name
           LIMIT 1 )
       , p.relid::regclass::TEXT
       , p.phase
       , ( SELECT count(*) FROM pg_stat_activity a WHERE a.leader_pid = p.pid AND a.pid <> p.pid )::INTEGER
       , ( SELECT count(*) FROM pg_stat_activity a
           WHERE ( a.pid = p.pid OR a.leader_pid = p.pid ) AND a.wait_event_type = 'IO' )::INTEGER
       , p.blocks_total
       , p.blocks_done
  FROM pg_stat_progress_create_index p
  WHERE p.datid = ( SELECT oid FROM pg_database WHERE datname = current_database() )
    AND ( p.relid = _table_name::regclass OR p.relid IN ( SELECT t.relid FROM pg_partition_tree( _table_name::regclass ) t ) )
  ORDER BY p.pid;
$function$
LANGUAGE sql STABLE
;

-- How many sessions hived runs hive.proc_help_restore_indexes in alongside its post-replay
-- hive.proc_restore_indexes of the table, on a host with _cores hardware threads: the custom setting
-- hive.index_restore_helpers, for every table, when it is set; otherwise, for hafd.account_operations,
-- whose reorder is the longest restore, one for every 4 threads beyond the first 4, at most 15, since each
-- session stages and sorts on one core and the reorder's steps are spread over every session; for
-- hafd.operations, whose index builds take longer than that reorder when run one after another, one for
-- every 8 threads beyond the first 8, at most 3, so that it runs as many builds beside the reorder as
-- hive.index_builds_beside_account_operations_reorder lets it; and none for the other tables, whose few
-- index builds run alongside those two.
-- The budget the tables share while their restores run at once: every build takes up to
-- maintenance_work_mem, split among its parallel workers, and asks for max_parallel_maintenance_workers
-- of them out of max_parallel_workers (and max_worker_processes). On a 32-thread host with 4 workers per
-- build out of 16 and 4 GB, hafd.operations builds 3 indexes at once (12 workers, 12 GB), and the other
-- tables' builds, mostly while hafd.account_operations is still reordered by its sessions, take the rest.
-- So hafd.operations leaves room for one more build's workers: it builds at most
-- max_parallel_workers / max_parallel_maintenance_workers - 1 indexes at once. A build that gets fewer
-- workers than it asks for runs on those it gets, or in its own session alone: oversubscribing slows it.
CREATE OR REPLACE FUNCTION hive.index_restore_helpers( in _table_name TEXT, in _cores INTEGER )
RETURNS INTEGER
AS
$function$
DECLARE
  __setting TEXT := NULLIF( current_setting( 'hive.index_restore_helpers', TRUE ), '' );
BEGIN
  IF __setting IS NOT NULL THEN
    IF __setting !~ '^[0-9]{1,4}$' THEN
      RAISE EXCEPTION 'hive.index_restore_helpers must be a number of sessions, not ''%''', __setting;
    END IF;
    RETURN __setting::INTEGER;
  END IF;

  IF _table_name = 'hafd.account_operations' THEN
    RETURN LEAST( 15, GREATEST( 0, _cores / 4 - 1 ) );
  END IF;
  IF _table_name = 'hafd.operations' THEN
    RETURN LEAST( 3, GREATEST( 0, _cores / 8 - 1 )
                , GREATEST( 0, current_setting( 'max_parallel_workers' )::INTEGER
                               / GREATEST( 1, current_setting( 'max_parallel_maintenance_workers' )::INTEGER ) - 2 ) );
  END IF;
  RETURN 0;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- The transaction-level advisory lock that hive.proc_restore_indexes holds while it builds
-- hive_account_operations_uq1 on the reordered hafd.account_operations.
CREATE OR REPLACE FUNCTION hive.account_operations_cluster_index_lock_key()
RETURNS BIGINT
AS
$function$
  SELECT hashtextextended( 'hive.proc_restore_indexes hive_account_operations_uq1', 0 );
$function$
LANGUAGE sql IMMUTABLE
;

-- Whether a session holds the advisory lock _key, taken as a bigint, in the current database. pg_locks splits
-- a bigint key into classid (high half) and objid (low half), objsubid 1.
CREATE OR REPLACE FUNCTION hive.is_advisory_lock_granted( in _key BIGINT )
RETURNS BOOLEAN
AS
$function$
  SELECT EXISTS( SELECT 1 FROM pg_locks
                 WHERE locktype = 'advisory' AND granted AND objsubid = 1
                   AND database = ( SELECT oid FROM pg_database WHERE datname = current_database() )
                   AND classid::BIGINT = ( _key >> 32 ) & 4294967295
                   AND objid::BIGINT = _key & 4294967295 );
$function$
LANGUAGE sql STABLE
;

-- Whether a session holds hive.account_operations_cluster_index_lock_key, i.e. builds hive_account_operations_uq1
-- on the reordered hafd.account_operations, which no CLUSTER rewrites afterwards.
CREATE OR REPLACE FUNCTION hive.is_account_operations_cluster_index_building()
RETURNS BOOLEAN
AS
$function$
  SELECT hive.is_advisory_lock_granted( hive.account_operations_cluster_index_lock_key() );
$function$
LANGUAGE sql STABLE
;

-- Whether the longest chain of the post-replay index restore runs: the restore of hafd.account_operations
-- holds hive.index_restore_lock_key and has not built hive_account_operations_uq1 yet, i.e. it stages, sorts
-- and copies back the table, or clusters it, or builds hive_account_operations_uq1 on it.
CREATE OR REPLACE FUNCTION hive.is_account_operations_reorder_running()
RETURNS BOOLEAN
AS
$function$
  SELECT hive.is_advisory_lock_granted( hive.index_restore_lock_key( 'hafd.account_operations' ) )
    AND EXISTS( SELECT 1 FROM hafd.indexes_constraints
                WHERE table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1'
                  AND status IN ( 'missing', 'creating' ) );
$function$
LANGUAGE sql STABLE
;

-- Whether the reorder of hafd.account_operations copies its sorted ranges back while its sessions are idle:
-- hive.is_account_operations_reorder_running, its ranges are staged and every one of them is sorted, i.e.
-- the staging table is left without partitions, and the copy-back that drops it has not committed. Reads
-- only the catalog: a lock on the reorder's tables, held by a caller that builds an index next, would stall
-- the restore that drops them.
CREATE OR REPLACE FUNCTION hive.is_account_operations_copyback_running()
RETURNS BOOLEAN
AS
$function$
  SELECT hive.is_account_operations_reorder_running()
    AND EXISTS( SELECT 1 FROM pg_class
                WHERE relnamespace = 'hafd'::regnamespace AND relname = 'account_operations_reorder_staging' )
    AND NOT EXISTS( SELECT 1 FROM pg_class
                    WHERE relnamespace = 'hafd'::regnamespace AND relname LIKE 'account\_operations\_reorder\_part\_%' );
$function$
LANGUAGE sql STABLE
;

-- How many index builds of the table, other than hafd.account_operations, hive.restore_next_index runs at
-- once, across the table's restore and its helpers, while hive.is_account_operations_reorder_running: the
-- custom setting hive.index_builds_beside_account_operations_reorder, for every table, when it is set; 0 holds
-- the builds back until hive_account_operations_uq1 is built. Otherwise 3 for hafd.operations and 1 for the
-- other tables. The builds share the host's I/O and memory with the reorder: three hafd.operations builds
-- beside it made its sort a quarter slower. But hafd.operations' builds, one at a time, outlast the reorder
-- by far, which made them the bound of the post-replay restore; three at once, the costliest first
-- (hive.index_restore_order), also share their scans of the table (synchronize_seqscans).
-- Their sessions read the setting, so it is set for the database or role, not for hived's session.
CREATE OR REPLACE FUNCTION hive.index_builds_beside_account_operations_reorder( in _table_name TEXT )
RETURNS INTEGER
AS
$function$
DECLARE
  __setting TEXT := NULLIF( current_setting( 'hive.index_builds_beside_account_operations_reorder', TRUE ), '' );
BEGIN
  IF __setting IS NULL THEN
    RETURN CASE WHEN _table_name = 'hafd.operations' THEN 3 ELSE 1 END;
  END IF;
  IF __setting !~ '^[0-9]{1,4}$' THEN
    RAISE EXCEPTION 'hive.index_builds_beside_account_operations_reorder must be a number of index builds, not ''%''', __setting;
  END IF;
  RETURN __setting::INTEGER;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- How many partial index builds of a table other than hafd.account_operations hive.restore_next_index runs
-- at once beside the one build hive.claim_index_build_slot allows, across the table's restore and its helpers,
-- while hive.is_account_operations_copyback_running: the custom setting
-- hive.index_builds_beside_account_operations_copyback, 0 when unset, which adds none. The copy-back is one
-- COPY FREEZE stream that bounds the post-replay restore, and builds beside it read the disks it writes to:
-- two partial hafd.operations builds beside it made it a fifth slower, so they wait for it by default.
-- Their sessions read the setting, so it is set for the database or role, not for hived's session.
CREATE OR REPLACE FUNCTION hive.index_builds_beside_account_operations_copyback()
RETURNS INTEGER
AS
$function$
DECLARE
  __setting TEXT := NULLIF( current_setting( 'hive.index_builds_beside_account_operations_copyback', TRUE ), '' );
BEGIN
  IF __setting IS NULL THEN
    RETURN 0;
  END IF;
  IF __setting !~ '^[0-9]{1,4}$' THEN
    RAISE EXCEPTION 'hive.index_builds_beside_account_operations_copyback must be a number of index builds, not ''%''', __setting;
  END IF;
  RETURN __setting::INTEGER;
END;
$function$
LANGUAGE plpgsql STABLE
;

-- Whether the caller may build an index of the table now: always for hafd.account_operations and while
-- hive.is_account_operations_reorder_running is FALSE; otherwise when it takes, until its transaction ends,
-- one of the table's hive.index_builds_beside_account_operations_reorder slots that no other session holds,
-- of which only the first while hive.is_account_operations_copyback_running: the copy-back is one stream,
-- slowed by every build beside it, and the partial builds that may join it have their own slots
-- (hive.claim_partial_index_build_slot). A build that took another slot before the copy-back started runs on.
CREATE OR REPLACE FUNCTION hive.claim_index_build_slot( in _table_name TEXT )
RETURNS BOOLEAN
AS
$function$
DECLARE
  __slot INTEGER;
  __slots INTEGER;
BEGIN
  IF _table_name = 'hafd.account_operations' OR NOT hive.is_account_operations_reorder_running() THEN
    RETURN TRUE;
  END IF;
  __slots := hive.index_builds_beside_account_operations_reorder( _table_name );
  IF hive.is_account_operations_copyback_running() THEN
    __slots := LEAST( __slots, 1 );
  END IF;
  FOR __slot IN 1 .. __slots LOOP
    IF pg_try_advisory_xact_lock( hashtextextended( format( 'hive.claim_index_build_slot %s %s', _table_name, __slot ), 0 ) ) THEN
      RETURN TRUE;
    END IF;
  END LOOP;
  RETURN FALSE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Whether the caller, held back by hive.claim_index_build_slot, may build a partial index of the table now
-- (hive.index_restore_class 2): while hive.is_account_operations_copyback_running, when it takes, until its
-- transaction ends, one of the table's hive.index_builds_beside_account_operations_copyback slots that no
-- other session holds.
CREATE OR REPLACE FUNCTION hive.claim_partial_index_build_slot( in _table_name TEXT )
RETURNS BOOLEAN
AS
$function$
DECLARE
  __slot INTEGER;
BEGIN
  IF _table_name = 'hafd.account_operations' OR NOT hive.is_account_operations_copyback_running() THEN
    RETURN FALSE;
  END IF;
  FOR __slot IN 1 .. hive.index_builds_beside_account_operations_copyback() LOOP
    IF pg_try_advisory_xact_lock( hashtextextended( format( 'hive.claim_partial_index_build_slot %s %s', _table_name, __slot ), 0 ) ) THEN
      RETURN TRUE;
    END IF;
  END LOOP;
  RETURN FALSE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Whether hive.restore_next_index may build the index or constraint: any but those of hafd.account_operations,
-- whose hive_account_operations_uq1 hive.proc_restore_indexes builds with the table's reorder, and whose
-- other indexes wait for that, i.e. until hive_account_operations_uq1 is past 'missing' and 'creating'.
-- Only its plain indexes go ahead while hive_account_operations_uq1 is built on the reordered table
-- (hive.is_account_operations_cluster_index_building): CREATE INDEX takes the SHARE lock the build holds,
-- while the constraints would queue an ACCESS EXCLUSIVE lock behind it, stalling the other index builds.
-- Of the partitioned table, an index or constraint once each partition has its index
-- (hive.are_account_operations_partition_indexes_built), when its partitions may get them
-- (hive.is_account_operations_partition_index_ready): its command then only attaches them.
CREATE OR REPLACE FUNCTION hive.is_index_restore_ready( in _table_name TEXT, in _index_constraint_name TEXT )
RETURNS BOOLEAN
AS
$function$
  SELECT _table_name <> 'hafd.account_operations' OR CASE WHEN hive.is_account_operations_partitioned() THEN
    hive.is_account_operations_partition_index_ready( _index_constraint_name )
    AND hive.are_account_operations_partition_indexes_built( _index_constraint_name )
  ELSE (
    _index_constraint_name <> 'hive_account_operations_uq1'
    AND ( NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                      WHERE table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1'
                        AND status IN ( 'missing', 'creating' ) )
          OR ( EXISTS( SELECT 1 FROM hafd.indexes_constraints
                       WHERE table_name = 'hafd.account_operations' AND index_constraint_name = _index_constraint_name AND is_index )
               AND hive.is_account_operations_cluster_index_building() ) ) ) END;
$function$
LANGUAGE sql STABLE
;

-- The class of an index build by its estimated length: 0 for an index whose key or predicate reads the
-- operation body, 1 for an index of every row of the table, 2 for a partial index.
CREATE OR REPLACE FUNCTION hive.index_restore_class( in _command TEXT )
RETURNS INTEGER
AS
$function$
  SELECT CASE
           WHEN _command ~* '\mbody_value\M' THEN 0
           WHEN _command !~* '\sWHERE\s' THEN 1
           ELSE 2
         END;
$function$
LANGUAGE sql IMMUTABLE
;

-- The predicate of a partial index's definition, NULL for an index of every row. The commands are matched
-- case-insensitively: hive.register_index_dependency stores them lowercased, pg_get_indexdef in upper case.
CREATE OR REPLACE FUNCTION hive.index_restore_predicate( in _command TEXT )
RETURNS TEXT
AS
$function$
  SELECT ( regexp_match( _command, '\swhere\s(.*)$', 'i' ) )[1];
$function$
LANGUAGE sql IMMUTABLE
;

-- An estimate of the work of an index build, relative to the other builds of its table: the rows it reads
-- times the times it decodes each. The rows: as many operation types as its predicate lists
-- (op_type_id IN (...), = ANY (ARRAY[...])), one for another predicate, and 1000, above any such list,
-- for an index of every row; the decodes: one for each reference to the operation body, at least one.
-- The rows of the operation types are not counted before the build, so each type counts the same.
CREATE OR REPLACE FUNCTION hive.index_restore_cost( in _command TEXT )
RETURNS INTEGER
AS
$function$
  SELECT CASE
           WHEN hive.index_restore_predicate( _command ) IS NULL THEN 1000
           ELSE COALESCE( cardinality( string_to_array(
                  ( regexp_match( hive.index_restore_predicate( _command )
                                , '\mop_type_id\s*(?:in\s*\(|=\s*any\s*\(\s*array\[)([^])]*)', 'i' ) )[1], ',' ) ), 1 )
         END
         * GREATEST( 1, ( SELECT count(*)::INTEGER FROM regexp_matches( _command, '\mbody_value\M', 'gi' ) ) );
$function$
LANGUAGE sql IMMUTABLE
;

-- The group of the table's plain index that hive.index_restore_order claims together. Every partial index that
-- does not read the operation body (hive.index_restore_class 2) is in the group 'partial': each sorts only the
-- few rows its predicate selects, so its build is bound by its scan of the table, which the group's builds
-- share (synchronize_seqscans). Three such indexes of hafd.operations took 470 s at once against 1,334 s one
-- after another. Of the other classes, the indexes named after the shortest of them, i.e. the index, the one
-- its name extends with '_...' and every other that extends that one, like an application's
-- hive_operations_comment_search_permlink, ..._author and ..._parent_author. That group is named by that
-- shortest name, the index's own when no other names it.
CREATE OR REPLACE FUNCTION hive.index_restore_group( in _table_name TEXT, in _command TEXT )
RETURNS TEXT
AS
$function$
  SELECT CASE WHEN hive.index_restore_class( _command ) = 2 THEN 'partial' ELSE
         COALESCE( ( SELECT ic.index_constraint_name FROM hafd.indexes_constraints ic
                     WHERE ic.table_name = _table_name AND ic.is_index AND NOT ic.is_constraint AND NOT ic.is_foreign_key
                       AND hive.index_restore_class( ic.command ) = hive.index_restore_class( _command )
                       AND ( self.name = ic.index_constraint_name OR starts_with( self.name, ic.index_constraint_name || '_' ) )
                     ORDER BY length( ic.index_constraint_name )
                     LIMIT 1 ), self.name ) END
  FROM ( SELECT ( SELECT index_constraint_name FROM hafd.indexes_constraints
                  WHERE table_name = _table_name AND command = _command LIMIT 1 ) AS name ) self;
$function$
LANGUAGE sql STABLE
;

-- The estimated work of the table's plain indexes of the class in the group (hive.index_restore_group).
CREATE OR REPLACE FUNCTION hive.index_restore_group_cost( in _table_name TEXT, in _class INTEGER, in _group TEXT )
RETURNS INTEGER
AS
$function$
  SELECT sum( hive.index_restore_cost( ic.command ) )::INTEGER FROM hafd.indexes_constraints ic
  WHERE ic.table_name = _table_name AND ic.is_index AND NOT ic.is_constraint AND NOT ic.is_foreign_key
    AND hive.index_restore_class( ic.command ) = _class
    AND ( _class = 2 OR ic.index_constraint_name = _group OR starts_with( ic.index_constraint_name, _group || '_' ) );
$function$
LANGUAGE sql STABLE
;

-- The rank of the table's plain index in hive.index_restore_order, lowest first: 0 for an index of every row whose
-- key is random with respect to the table's insert order (hive.default_massive_sync_index_class 'defer', e.g.
-- hive_operations_op_type_id_block_num), 1 for an index whose key or predicate reads the operation body, 2 for
-- another index of every row, whose key follows the insert order, and 3 for a partial index (hive.index_restore_class).
-- Every build reads the whole table, and the builds of hafd.operations are bound by those reads: three of them at
-- once took as long each as the three one after another. Of the builds, the one of every row in random key order
-- also sorts and writes every row, in runs that spill to disk, so it slows the most when it runs late beside the
-- others; claimed first, it no longer ends the restore alone on an otherwise idle host.
CREATE OR REPLACE FUNCTION hive.index_restore_rank( in _table_name TEXT, in _command TEXT )
RETURNS INTEGER
AS
$function$
  SELECT CASE hive.index_restore_class( _command )
           WHEN 0 THEN 1
           WHEN 1 THEN CASE WHEN hive.default_massive_sync_index_class(
                                   _table_name, ( SELECT index_constraint_name FROM hafd.indexes_constraints
                                                  WHERE table_name = _table_name AND command = _command LIMIT 1 ) )
                                 IS NOT DISTINCT FROM 'keep' THEN 2 ELSE 0 END
           ELSE 3
         END;
$function$
LANGUAGE sql STABLE
;

-- The order in which hive.restore_next_index claims the plain indexes of the table, lowest first: an estimate
-- of how long each takes to build, longest first, so that, with helpers, the longest builds start at once
-- and the short ones fill in at the end. The build time is not known before the build, so by rank
-- (hive.index_restore_rank): an index of every row in random key order, which sorts and writes every row, first;
-- then an index whose key or predicate reads the operation body, which each row it selects has to be decoded for;
-- then an index of every row in insert order; then a partial index, which sorts only the rows its predicate selects,
-- all of them one group. Within each, the groups of indexes (hive.index_restore_group) one after another,
-- so that the sessions start a group's builds at once and share their scans of the table
-- (synchronize_seqscans) and of the rows they decode, the group of the most work first
-- (hive.index_restore_group_cost, then a hash of its name, which keeps a group together); within a group,
-- the index of the most work first (hive.index_restore_cost), then the longer definition.
CREATE OR REPLACE FUNCTION hive.index_restore_order( in _table_name TEXT, in _command TEXT )
RETURNS INTEGER[]
AS
$function$
  SELECT ARRAY[ hive.index_restore_rank( _table_name, _command )
              , -COALESCE( hive.index_restore_group_cost( _table_name, hive.index_restore_class( _command ), g.name )
                         , hive.index_restore_cost( _command ) )
              , hashtext( COALESCE( g.name, _command ) )
              , -hive.index_restore_cost( _command )
              , -length( _command ) ]
  FROM ( SELECT hive.index_restore_group( _table_name, _command ) AS name ) g;
$function$
LANGUAGE sql STABLE
;

-- Claims a 'missing' index or PK/UNIQUE constraint of the table that no session is building and builds
-- it with hive.restore_index, or the table's NOT NULL constraints with hive.restore_not_null_constraints,
-- in the caller's transaction, which commits next, if hive.is_index_restore_ready. Plain indexes are
-- claimed in hive.index_restore_order. Returns FALSE when there is nothing to claim, or when the table's
-- builds are held back beside the reorder of hafd.account_operations (hive.claim_index_build_slot), but for
-- its partial indexes beside the reorder's copy-back (hive.claim_partial_index_build_slot).
-- Attaching a constraint's index needs an ACCESS EXCLUSIVE lock, which would wait, stalling the readers
-- of the table queued behind it, for every index build of another session, or deadlock with another
-- attach: so a table's PK/UNIQUE constraints are built one at a time, and its NOT NULL constraints and
-- plain indexes only after them, but for hive_account_operations_uq1, which hive.proc_restore_indexes builds
-- and attaches in its own transaction (hive.is_index_restore_ready). Of the partitioned hafd.account_operations, the
-- partitions' indexes are claimed first (hive.restore_next_account_operations_partition_index).
CREATE OR REPLACE FUNCTION hive.restore_next_index( in _table_name TEXT )
RETURNS BOOLEAN
AS
$function$
DECLARE
  __command TEXT;
  __partial_only BOOLEAN := FALSE;
BEGIN
  IF NOT hive.claim_index_build_slot( _table_name ) THEN
    IF NOT hive.claim_partial_index_build_slot( _table_name ) THEN
      RETURN FALSE;
    END IF;
    __partial_only := TRUE;
  END IF;

  IF _table_name = 'hafd.account_operations' AND hive.is_account_operations_partitioned()
     AND hive.restore_next_account_operations_partition_index() THEN
    RETURN TRUE;
  END IF;

  IF NOT __partial_only AND pg_try_advisory_xact_lock( hashtextextended( 'hive.restore_next_index ' || _table_name, 0 ) ) THEN
    SELECT ic.command INTO __command
    FROM hafd.indexes_constraints ic
    WHERE ic.table_name = _table_name AND ic.is_foreign_key = FALSE AND ic.status = 'missing' AND ic.is_constraint
      AND hive.is_index_restore_ready( ic.table_name, ic.index_constraint_name )
    LIMIT 1
    FOR UPDATE OF ic SKIP LOCKED;
  END IF;

  IF __command IS NULL AND NOT __partial_only AND NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                                       WHERE table_name = _table_name AND is_foreign_key = FALSE AND status = 'missing' AND is_constraint )
     AND hive.restore_not_null_constraints( _table_name ) THEN
    RETURN TRUE;
  END IF;

  IF __command IS NULL THEN
    SELECT ic.command INTO __command
    FROM hafd.indexes_constraints ic
    WHERE ic.table_name = _table_name AND ic.is_foreign_key = FALSE AND ic.status = 'missing' AND NOT ic.is_constraint
      AND hive.is_index_restore_ready( ic.table_name, ic.index_constraint_name )
      AND ( NOT __partial_only OR hive.index_restore_class( ic.command ) = 2 )
      AND NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                      WHERE table_name = _table_name AND is_foreign_key = FALSE AND status = 'missing' AND is_constraint
                        AND NOT ( table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1'
                                  AND hive.is_account_operations_cluster_index_building() ) )
    ORDER BY hive.index_restore_order( ic.table_name, ic.command ), ic.index_constraint_name
    LIMIT 1
    FOR UPDATE OF ic SKIP LOCKED;
  END IF;

  IF __command IS NULL THEN
    RETURN FALSE;
  END IF;
  PERFORM hive.restore_index( __command );
  RETURN TRUE;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Helps a hive.proc_restore_indexes of the table that runs in another session: does steps of the
-- reorder of hafd.account_operations (hive.do_account_operations_reorder_step) and builds the table's
-- indexes that are ready (hive.restore_next_index), committing after each. Returns once the table has
-- no index left to restore, or when no session holds hive.index_restore_lock_key of the table, which
-- hived takes before it starts helpers. A helper that fails loses nothing: what it did not commit
-- is done by the restore. Must be CALLed outside a transaction block.
CREATE OR REPLACE PROCEDURE hive.proc_help_restore_indexes( in _table_name TEXT )
LANGUAGE plpgsql
AS
$procedure$
DECLARE
  __lock_key BIGINT := hive.index_restore_lock_key( _table_name );
BEGIN
  LOOP
    IF _table_name = 'hafd.account_operations' THEN
      IF hive.do_account_operations_reorder_step() THEN
        COMMIT;
        CONTINUE;
      END IF;
      -- releases the reorder's steps, which hive.proc_restore_indexes drops while this session may build an index
      COMMIT;
    END IF;
    IF hive.restore_next_index( _table_name ) THEN
      COMMIT;
      CONTINUE;
    END IF;

    EXIT WHEN NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                          WHERE table_name = _table_name AND is_foreign_key = FALSE AND status IN ( 'missing', 'creating' ) );
    IF pg_try_advisory_lock_shared( __lock_key ) THEN
      PERFORM pg_advisory_unlock_shared( __lock_key );
      EXIT;
    END IF;
    PERFORM pg_sleep( 1 );
    COMMIT;
  END LOOP;
END;
$procedure$
;

-- hive.restore_indexes, committing after each index build, the reorder of hafd.account_operations
-- and the ANALYZE, so a restore holds back the vacuum horizon only for the statement that is running,
-- not for the whole table. hafd.account_operations is reordered as hive.account_operations_reorder_method
-- says, by CLUSTER when hive.account_operations_reorder_space_suffices finds too little free space for
-- the rewrite. Sessions running hive.proc_help_restore_indexes share the reorder's steps and the index
-- builds with it; it holds hive.index_restore_lock_key while it runs. When the rewrite's copy-back is
-- left to the caller (hive.account_operations_copyback_method() = 'copy'), it returns once the table is
-- staged, with hive.account_operations_copyback_state() 'sorting': the caller sorts the ranges
-- (hive.proc_do_account_operations_reorder_steps( 'sort' )) while it copies the sorted ones back
-- (hive.start_account_operations_copyback); CALLed again after the caller's copy-back, it goes on with the
-- table's indexes. The partitioned table's sorted ranges become its partitions instead
-- (hive.attach_account_operations_ranges), with 'copy' once the caller has sorted the ranges, which the procedure
-- leaves to it with hive.account_operations_copyback_state() 'copying' (hive.start_account_operations_range_copy);
-- the indexes of hive_account_operations_uq1 and then of the other indexes are built per partition, by this session
-- and the helpers at once (hive.restore_next_account_operations_partition_index), and attached on the table.
-- The partitioned table is reordered by CLUSTER, too, when it has foreign keys, which an attach would check by
-- scanning each partition. Must be CALLed outside a transaction block.
CREATE OR REPLACE PROCEDURE hive.proc_restore_indexes( in _table_name TEXT )
LANGUAGE plpgsql
AS
$procedure$
DECLARE
  __command TEXT;
  __rewrite BOOLEAN := FALSE;
  __copied BOOLEAN := FALSE;
  __state TEXT;
  __lock_key BIGINT := hive.index_restore_lock_key( _table_name );
BEGIN
  PERFORM pg_advisory_lock( __lock_key );
  PERFORM hive.reset_interrupted_index_restores( _table_name );
  RAISE NOTICE 'Index build order of %: %', _table_name, COALESCE( (
    SELECT string_agg( format( '%s (rank %s, class %s, group %s of cost %s, cost %s)', index_constraint_name
                             , hive.index_restore_rank( table_name, command )
                             , hive.index_restore_class( command ), hive.index_restore_group( table_name, command )
                             , hive.index_restore_group_cost( table_name, hive.index_restore_class( command )
                                                            , hive.index_restore_group( table_name, command ) )
                             , hive.index_restore_cost( command ) )
                     , ', ' ORDER BY hive.index_restore_order( table_name, command ), index_constraint_name )
    FROM hafd.indexes_constraints
    WHERE table_name = _table_name AND is_index AND NOT is_constraint AND NOT is_foreign_key AND status = 'missing' ), 'none' );
  COMMIT;

  IF _table_name = 'hafd.account_operations' AND hive.is_account_operations_partitioned() THEN
    __command := hive.missing_account_operations_cluster_index();
    IF __command IS NOT NULL THEN
      __state := hive.account_operations_copyback_state();
      IF __state IS NULL AND hive.account_operations_reorder_method() = 'rewrite'
         AND NOT EXISTS( SELECT 1 FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' )
         AND hive.account_operations_reorder_space_suffices() THEN
        RAISE NOTICE 'Reordering hafd.account_operations by (account_id, account_op_seq_no) into account_id range partitions...';
        PERFORM hive.prepare_account_operations_reorder( _copy => hive.account_operations_copyback_method() = 'copy' );
        COMMIT;
        CALL hive.proc_do_account_operations_reorder_steps( 'stage' );
        __state := hive.account_operations_copyback_state();
      END IF;

      IF __state = 'copying' AND hive.account_operations_copyback_method() = 'copy' THEN
        RAISE NOTICE 'Leaving the sort of the staged ranges of hafd.account_operations to the caller (hive.account_operations_copyback = ''copy'')';
        PERFORM pg_advisory_unlock( __lock_key );
        RETURN;
      END IF;
      IF __state = 'copying' THEN
        -- left to a caller that copies them no more: the ranges it did not copy are sorted here
        UPDATE hafd.account_operations_reorder_steps SET kind = 'sort' WHERE kind = 'copy' AND NOT done;
        __state := 'staged';
      END IF;
      IF __state = 'staged' THEN
        COMMIT;
        CALL hive.proc_do_account_operations_reorder_steps( 'sort' );
        __state := hive.account_operations_copyback_state();
      END IF;
      IF __state = 'sorted' THEN
        PERFORM hive.attach_account_operations_ranges();
        COMMIT;
        __state := 'attached';
      END IF;

      IF __state = 'attached' THEN
        __rewrite := TRUE;
        -- lets this session and the helpers build hive_account_operations_uq1 on the partitions
        -- (hive.is_account_operations_partition_index_ready) and attach it once each has its index
        PERFORM pg_advisory_lock( hive.account_operations_cluster_index_lock_key() );
        COMMIT;
        LOOP
          IF hive.restore_next_index( _table_name ) THEN
            COMMIT;
            CONTINUE;
          END IF;
          EXIT WHEN hive.missing_account_operations_cluster_index() IS NULL
            AND NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints
                            WHERE table_name = 'hafd.account_operations' AND index_constraint_name = 'hive_account_operations_uq1' AND status = 'creating' );
          -- helpers are building the last partitions' indexes
          PERFORM pg_sleep( 1 );
          COMMIT;
        END LOOP;
        PERFORM pg_advisory_unlock( hive.account_operations_cluster_index_lock_key() );
      ELSIF hive.restore_account_operations_cluster_index() THEN
        COMMIT;
        PERFORM hive.cluster_account_operations();
        COMMIT;
      END IF;
    END IF;

    -- in a transaction of its own: dropping the steps locks them, which the helpers read; also what a restore
    -- interrupted after hive_account_operations_uq1 was attached left behind
    IF __rewrite OR __command IS NULL THEN
      PERFORM hive.drop_account_operations_reorder_tables();
      COMMIT;
    END IF;
  ELSIF _table_name = 'hafd.account_operations' THEN
    __command := hive.missing_account_operations_cluster_index();
    IF __command IS NOT NULL AND hive.account_operations_copyback_state() IS NOT DISTINCT FROM 'copied' THEN
      __copied := TRUE;
    ELSIF hive.account_operations_reorder_method() = 'rewrite' AND __command IS NOT NULL THEN
      __rewrite := hive.account_operations_reorder_space_suffices();
    END IF;

    IF __rewrite AND hive.account_operations_copyback_method() = 'copy' THEN
      RAISE NOTICE 'Reordering hafd.account_operations by (account_id, account_op_seq_no), to be sorted and copied back by the caller...';
      PERFORM hive.prepare_account_operations_reorder();
      COMMIT;
      CALL hive.proc_do_account_operations_reorder_steps( 'stage' );
      RAISE NOTICE 'Leaving the sort and the copy-back of the staged hafd.account_operations to the caller (hive.account_operations_copyback = ''copy'')';
      PERFORM pg_advisory_unlock( __lock_key );
      RETURN;
    END IF;

    IF __rewrite OR __copied THEN
      -- reordered again when interrupted before hive_account_operations_uq1 commits, but for a copied table,
      -- whose steps, recording the copy-back, are dropped after it
      IF __rewrite THEN
        CALL hive.proc_reorder_account_operations();
      END IF;
      -- lets the helpers build the table's plain indexes alongside (hive.is_index_restore_ready)
      PERFORM pg_advisory_xact_lock( hive.account_operations_cluster_index_lock_key() );
      PERFORM hive.restore_index( __command );
      ALTER TABLE hafd.account_operations CLUSTER ON hive_account_operations_uq1;
      COMMIT;
    ELSIF hive.restore_account_operations_cluster_index() THEN
      COMMIT;
      PERFORM hive.cluster_account_operations();
      COMMIT;
    END IF;

    -- only now, in a transaction of its own: dropping the steps locks them, which the helpers read; also
    -- what a restore interrupted after hive_account_operations_uq1 committed left behind
    IF __rewrite OR __copied OR __command IS NULL THEN
      PERFORM hive.drop_account_operations_reorder_tables();
      COMMIT;
    END IF;
  END IF;

  LOOP
    IF hive.restore_next_index( _table_name ) THEN
      COMMIT;
      CONTINUE;
    END IF;
    EXIT WHEN NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = _table_name AND is_foreign_key = FALSE AND status = 'missing' );
    -- helpers are building the last indexes
    PERFORM pg_sleep( 1 );
    COMMIT;
  END LOOP;

  EXECUTE format( 'ANALYZE %s',  _table_name );
  COMMIT;

  PERFORM pg_advisory_unlock( __lock_key );
  RAISE NOTICE 'Finished restoring any dropped indexes on %', _table_name;
END;
$procedure$
;

CREATE OR REPLACE FUNCTION hive.restore_foreign_keys( in _table_name TEXT )
    RETURNS VOID
AS
$function$
DECLARE
    __command TEXT;
    __cursor REFCURSOR;
BEGIN
    IF _table_name = 'hafd.account_operations' AND NOT hive.account_operations_keeps_foreign_keys() THEN
        DELETE FROM hafd.indexes_constraints WHERE table_name = _table_name AND is_foreign_key;
        IF FOUND THEN
            RAISE NOTICE 'Not restoring the foreign keys of the partitioned hafd.account_operations: PostgreSQL % takes no NOT VALID foreign key on a partitioned table', current_setting( 'server_version' );
        END IF;
        RETURN;
    END IF;

    --restoring foreign keys
    OPEN __cursor FOR ( SELECT command FROM hafd.indexes_constraints WHERE table_name = _table_name AND is_foreign_key = TRUE AND status = 'missing' );
    LOOP
    FETCH __cursor INTO __command;
        EXIT WHEN NOT FOUND;
        EXECUTE __command;
        UPDATE hafd.indexes_constraints SET status = 'created' WHERE command = __command;
    END LOOP;
    CLOSE __cursor;

END;
$function$
LANGUAGE plpgsql VOLATILE
;

CREATE OR REPLACE FUNCTION hive.remove_inconsistent_irreversible_data()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __consistent_block INTEGER := NULL;
    __is_dirty BOOL := TRUE;
BEGIN
    SELECT consistent_block, is_dirty INTO __consistent_block, __is_dirty FROM hafd.hive_state;

    IF ( __is_dirty = FALSE ) THEN
        RETURN;
    END IF;

    DELETE FROM hafd.account_operations hao
    WHERE hafd.operation_id_to_block_num(hao.operation_id) > __consistent_block;

    DELETE FROM hafd.applied_hardforks WHERE block_num > __consistent_block;

    DELETE FROM hafd.operations WHERE hafd.operation_id_to_block_num(id) > __consistent_block;

    DELETE FROM hafd.transactions_multisig htm
    USING hafd.transactions ht
    WHERE ht.block_num > __consistent_block AND ht.trx_hash = htm.trx_hash;

    DELETE FROM hafd.transactions WHERE block_num > __consistent_block;

    DELETE FROM hafd.accounts WHERE block_num > __consistent_block;

    DELETE FROM hafd.blocks WHERE num > __consistent_block;

    UPDATE hafd.hive_state SET is_dirty = FALSE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.register_index_dependency(
    _context_name TEXT,
    _create_index_command TEXT
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __table_name TEXT;
    __index_name TEXT;
    __canonicalized_command TEXT;
    __context_id INT;
BEGIN
    -- Lookup the context_id using context_name
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

        -- Abort with an error message if no context_id is found
    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context % not found in hafd.contexts', _context_name;
    END IF;

    -- Parse the index description
    SELECT table_name, index_name, canonicalized_command
    INTO __table_name, __index_name, __canonicalized_command
    FROM hive.parse_create_index_command(_create_index_command);

    -- Upsert the index dependency
    INSERT INTO hafd.indexes_constraints (
        table_name, 
        index_constraint_name, 
        command, 
        is_constraint, 
        is_index, 
        is_foreign_key, 
        status, 
        contexts
    )
    VALUES (
        __table_name,
        __index_name,
        __canonicalized_command,
        FALSE,
        TRUE,
        FALSE,
        CASE WHEN EXISTS (
            SELECT 1 FROM pg_indexes
            WHERE schemaname = split_part(__table_name, '.', 1)
              AND indexname = __index_name
        ) THEN 'created'::hafd.index_status ELSE 'missing'::hafd.index_status END,
        ARRAY[__context_id]
    )
    ON CONFLICT (table_name, index_constraint_name) DO UPDATE
    SET contexts = array_append(hafd.indexes_constraints.contexts, __context_id)
    WHERE NOT (__context_id = ANY(hafd.indexes_constraints.contexts));
END;
$BODY$
;
/*
CREATE OR REPLACE FUNCTION hive.wait_till_registered_indexes_created(
    _app_context TEXT
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    index_record RECORD;
    __start_time TIMESTAMP;
    __end_time TIMESTAMP;
    __duration INTERVAL;
BEGIN
    RAISE NOTICE 'Starting to wait for registered indexes to be created for context %', _app_context;
    __start_time := clock_timestamp();

    LOOP
        EXIT WHEN NOT EXISTS (
        SELECT 1
        FROM hafd.indexes_constraints
        WHERE contexts @> ARRAY[(SELECT id FROM hafd.contexts WHERE name = _app_context)] AND status <> 'created'
        );
        RAISE NOTICE 'Sleeping for 10 seconds waiting for indexes to be created';
        PERFORM pg_sleep(10);
    END LOOP;


    __end_time := clock_timestamp();
    __duration := __end_time - __start_time;
    RAISE NOTICE 'Finished waiting for registered indexes to be created for context % in % seconds', _app_context, EXTRACT(EPOCH FROM __duration);
END;
$BODY$
;
*/

CREATE OR REPLACE FUNCTION hive.check_if_registered_indexes_created(
    _app_context TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __context_id INT;
BEGIN
    RAISE NOTICE 'Checking if registered indexes are created for context %', _app_context;
    -- Lookup the context_id using context_name
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _app_context;

    -- Abort with an error message if no context_id is found
    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context % not found in hafd.contexts', _app_context;
    END IF;

    -- Check if there are any indexes that are not created yet
    RETURN NOT EXISTS (
        SELECT 1
        FROM hafd.indexes_constraints
        WHERE contexts @> ARRAY[__context_id] AND status <> 'created'
    );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.parse_create_index_command(
    create_index_command TEXT
)
RETURNS TABLE (
    table_name TEXT,
    index_name TEXT,
    canonicalized_command TEXT
)
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    _matches TEXT[];
BEGIN
    -- Extract the table name and index name using regex
    _matches := regexp_matches(create_index_command, '^\s*CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:IF NOT EXISTS\s+)?(\w+)\s+ON\s+(\w+\.\w+)(?:\s+ONLY\s*)?', 'i');
    IF array_length(_matches, 1) = 2 THEN
        index_name := _matches[1];
        table_name := _matches[2];
    ELSE
        RAISE EXCEPTION 'Invalid CREATE INDEX command: %', create_index_command;
    END IF;

    -- Canonicalize the command by removing extra spaces and converting to lower case
    canonicalized_command := lower(regexp_replace(create_index_command, '\s+', ' ', 'g'));

    RETURN QUERY SELECT table_name, index_name, canonicalized_command;
END;
$BODY$
;

-- Removes the context from the contexts depending on the index, and drops the index when no context
-- depends on it any more (HAF-internal dependencies are marked as being dependent on context 0 to prevent their removal)
CREATE OR REPLACE FUNCTION hive.remove_index_dependency(
    _context_id INT,
    _table_name TEXT,
    _index_constraint_name TEXT
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __remaining_contexts INT[];
BEGIN
    UPDATE hafd.indexes_constraints
    SET contexts = array_remove(contexts, _context_id)
    WHERE table_name = _table_name AND index_constraint_name = _index_constraint_name
    RETURNING contexts INTO __remaining_contexts;

    IF NOT FOUND OR array_length(__remaining_contexts, 1) IS NOT NULL THEN
        RETURN;
    END IF;

    EXECUTE 'DROP INDEX IF EXISTS ' || split_part(_table_name, '.', 1) || '.' || _index_constraint_name;
    DELETE FROM hafd.indexes_constraints WHERE table_name = _table_name AND index_constraint_name = _index_constraint_name;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.remove_index_dependencies(
    _context_name TEXT
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __context_id INT;
    __index_record RECORD;
BEGIN
    -- Lookup the context_id using context_name
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    -- Abort with an error message if no context_id is found
    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context % not found in hafd.contexts', _context_name;
    END IF;

    -- Loop through each index that the context is dependent on
    FOR __index_record IN
        SELECT table_name, index_constraint_name
        FROM hafd.indexes_constraints
        WHERE contexts @> ARRAY[__context_id]
    LOOP
        PERFORM hive.remove_index_dependency(__context_id, __index_record.table_name, __index_record.index_constraint_name);
    END LOOP;
END;
$BODY$
;

-- _kind: 'full' (VACUUM FULL ANALYZE), 'vacuum' (VACUUM (ANALYZE)), 'analyze' (ANALYZE)
-- or 'freeze' (VACUUM (FREEZE, ANALYZE)). Requests of different kinds for one table are
-- kept separately and hived runs 'full' before the others.
CREATE OR REPLACE FUNCTION hive.app_request_table_vacuum(
    _schema_name TEXT,
    _table_name TEXT,
    _min_interval INTERVAL DEFAULT NULL,
    _kind TEXT DEFAULT 'full'
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
BEGIN
    IF _kind IS NULL OR _kind NOT IN ('full', 'vacuum', 'analyze', 'freeze') THEN
        RAISE EXCEPTION 'Invalid vacuum kind %, expected one of: full, vacuum, analyze, freeze', quote_nullable(_kind)
            USING ERRCODE = '22023';
    END IF;

    IF to_regclass(format('%I.%I', _schema_name, _table_name)) IS NULL THEN
        RAISE EXCEPTION 'Table %.% does not exist', _schema_name, _table_name
            USING ERRCODE = '42P01';
    END IF;

    IF _min_interval IS NOT NULL THEN
        -- Check if the table has been vacuumed recently
        IF EXISTS (
            SELECT 1
            FROM hafd.vacuum_requests
            WHERE schema_name = _schema_name
            AND table_name = _table_name
            AND kind = _kind
            AND last_vacuumed_time > NOW() - _min_interval
        ) THEN
            -- routine in live sync (applications ask after every block); keep it
            -- out of application logs
            RAISE DEBUG 'Vacuum (%) request for table %.% ignored due to recent vacuum.', _kind, _schema_name, _table_name;
            RETURN;
        END IF;
    END IF;

    -- Insert or update the vacuum request
    INSERT INTO hafd.vacuum_requests (schema_name, table_name, kind, status)
    VALUES (_schema_name, _table_name, _kind, 'requested')
    ON CONFLICT (schema_name, table_name, kind) DO UPDATE
    SET status = 'requested',
        error_message = NULL;

    RAISE NOTICE 'Vacuum (%) request for table %.% submitted.', _kind, _schema_name, _table_name;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_request_table_vacuum(
    _qualified_table_name TEXT,
    _min_interval INTERVAL DEFAULT NULL,
    _kind TEXT DEFAULT 'full'
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    _schema_name TEXT;
    _table_name TEXT;
    _parsed_ident TEXT[];
    _candidate_schema TEXT;
BEGIN
    _parsed_ident := parse_ident(_qualified_table_name);

    IF array_length(_parsed_ident, 1) = 2 THEN
        _schema_name := _parsed_ident[1];
        _table_name := _parsed_ident[2];
    ELSIF array_length(_parsed_ident, 1) = 1 THEN
        _table_name := _parsed_ident[1];

        FOREACH _candidate_schema IN ARRAY array_cat(ARRAY[CURRENT_SCHEMA], current_schemas(false)) LOOP
            IF to_regclass(format('%I.%I', _candidate_schema, _table_name)) IS NOT NULL THEN
                _schema_name := _candidate_schema;
                EXIT;
            END IF;
        END LOOP;

        IF _schema_name IS NULL THEN
            RAISE EXCEPTION 'Table % does not exist in search_path %', _table_name, current_setting('search_path')
                USING ERRCODE = '42P01';
        END IF;
    ELSE
        RAISE EXCEPTION 'Invalid table name: %', _qualified_table_name;
    END IF;

    PERFORM hive.app_request_table_vacuum(_schema_name, _table_name, _min_interval, _kind);
END;
$BODY$
;
/*
CREATE OR REPLACE FUNCTION hive.app_wait_for_table_vacuum(
    _table_name TEXT
)
RETURNS void
LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __start_time TIMESTAMP;
    __end_time TIMESTAMP;
    __duration INTERVAL;
BEGIN
    RAISE NOTICE 'Waiting for vacuum to complete for table %', _table_name;
    __start_time := clock_timestamp();

    LOOP
        EXIT WHEN NOT EXISTS (
            SELECT 1
            FROM hafd.vacuum_requests
            WHERE table_name = _table_name
            AND status <> 'vacuumed'            
        );
        RAISE NOTICE 'Sleeping for 1 seconds waiting for vacuum to be done';
        PERFORM pg_sleep(1);
    END LOOP;

    __end_time := clock_timestamp();
    __duration := __end_time - __start_time;
    RAISE NOTICE 'Vacuum completed for table % in % seconds', _table_name, EXTRACT(EPOCH FROM __duration);
END;
$BODY$
;
*/
