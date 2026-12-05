SELECT pg_catalog.pg_extension_config_dump( 'hafd.account_operations_clustered_partitions', '' );

-- Upkeep of the partitions of the partitioned hafd.account_operations between massive syncs: the rows live sync
-- inserts land at the end of their partition, out of (account_id, account_op_seq_no) order, so each partition's
-- unclustered tail is tracked (hafd.account_operations_clustered_partitions) and the partitions whose tail grew too
-- long are re-clustered one by one (hive.cluster_account_operations_partition), which hived's haf_monitor does live.
-- A partition that grew too large is split (hive.split_account_operations_partition).

-- The rows inserted into _partition since its statistics were last reset, those of the caller's transaction included.
CREATE OR REPLACE FUNCTION hive.account_operations_partition_inserts( _partition REGCLASS )
RETURNS BIGINT
AS
$function$
  SELECT pg_stat_get_tuples_inserted( _partition ) + pg_stat_get_xact_tuples_inserted( _partition );
$function$
LANGUAGE sql STABLE
;

-- Records that partition _partition of hafd.account_operations is in (account_id, account_op_seq_no) order, holding
-- _rows rows, when its count of inserted rows (hive.account_operations_partition_inserts) is _inserted.
CREATE OR REPLACE FUNCTION hive.record_account_operations_partition_order( _partition REGCLASS, _inserted BIGINT, _rows BIGINT )
RETURNS VOID
AS
$function$
  INSERT INTO hafd.account_operations_clustered_partitions( partition_name, inserted_at_order, ordered_rows, ordered_at )
  SELECT relname, _inserted, _rows, now() FROM pg_class WHERE oid = _partition
  ON CONFLICT ( partition_name ) DO UPDATE
  SET inserted_at_order = EXCLUDED.inserted_at_order, ordered_rows = EXCLUDED.ordered_rows, ordered_at = EXCLUDED.ordered_at;
$function$
LANGUAGE sql VOLATILE
;

-- Brings hafd.account_operations_clustered_partitions in line with the partitions of hafd.account_operations: forgets
-- those dropped, and counts those it has no row of, e.g. of a database created before it, as ordered now.
CREATE OR REPLACE FUNCTION hive.track_account_operations_partitions()
RETURNS VOID
AS
$function$
BEGIN
  DELETE FROM hafd.account_operations_clustered_partitions cp
  WHERE NOT EXISTS( SELECT 1 FROM hive.account_operations_leaves() l JOIN pg_class c ON c.oid = l WHERE c.relname = cp.partition_name )
     OR NOT hive.is_account_operations_partitioned();
  IF NOT hive.is_account_operations_partitioned() THEN
    RETURN;
  END IF;
  INSERT INTO hafd.account_operations_clustered_partitions( partition_name, inserted_at_order, ordered_rows, ordered_at )
  SELECT c.relname, hive.account_operations_partition_inserts( l ), GREATEST( c.reltuples, 0 )::BIGINT, now()
  FROM hive.account_operations_leaves() l JOIN pg_class c ON c.oid = l
  ON CONFLICT ( partition_name ) DO NOTHING;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- Each tracked partition of hafd.account_operations with its unclustered tail: the rows inserted into it since the
-- reorder that attached it, its last CLUSTER or its split, as many as its count of inserted rows grew since. After the
-- count was reset (a crash, pg_stat_reset), all the rows counted since. ordered_rows are its rows at that time. In a
-- database restored from a dump, whose partitions' counts start from the rows the restore loaded, the tail carries
-- over, unless rows were deleted since, e.g. by pruning: then all the rows are its tail.
CREATE OR REPLACE FUNCTION hive.account_operations_partition_tails()
RETURNS TABLE( relid REGCLASS, tail_rows BIGINT, ordered_rows BIGINT, ordered_at TIMESTAMP )
AS
$function$
  SELECT c.oid::REGCLASS
       , CASE WHEN i.inserted >= cp.inserted_at_order THEN i.inserted - cp.inserted_at_order ELSE i.inserted END
       , cp.ordered_rows
       , cp.ordered_at
  FROM hafd.account_operations_clustered_partitions cp
  JOIN pg_class c ON c.relnamespace = 'hafd'::regnamespace AND c.relname = cp.partition_name AND c.relispartition
  CROSS JOIN LATERAL ( SELECT hive.account_operations_partition_inserts( c.oid ) AS inserted ) i
  ORDER BY cp.partition_name;
$function$
LANGUAGE sql STABLE
;

-- The partitions of hafd.account_operations to re-cluster (hive.cluster_account_operations_partition): those with a
-- clustering index whose unclustered tail (hive.account_operations_partition_tails) is at least _min_tail_percent
-- percent of the rows they had when ordered and at least _min_tail_rows rows, the longest tails first. Tracks the
-- partitions first (hive.track_account_operations_partitions); the caller commits.
CREATE OR REPLACE FUNCTION hive.account_operations_partitions_to_cluster( _min_tail_percent FLOAT8, _min_tail_rows BIGINT )
RETURNS TABLE( relid REGCLASS, tail_rows BIGINT, ordered_rows BIGINT )
AS
$function$
#variable_conflict use_column
BEGIN
  PERFORM hive.track_account_operations_partitions();
  RETURN QUERY
  SELECT t.relid, t.tail_rows, t.ordered_rows
  FROM hive.account_operations_partition_tails() t
  WHERE t.tail_rows >= _min_tail_rows AND t.tail_rows >= _min_tail_percent / 100 * t.ordered_rows
    AND EXISTS( SELECT 1 FROM pg_index i WHERE i.indrelid = t.relid AND i.indisclustered AND i.indisvalid )
  ORDER BY t.tail_rows DESC, t.relid::TEXT;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- CLUSTER of partition _partition of hafd.account_operations on its clustering index, recorded as ordered
-- (hafd.account_operations_clustered_partitions). The ACCESS EXCLUSIVE lock it takes on the partition, which every
-- read and write of the partition then waits for until the transaction ends, is waited for at most _lock_timeout:
-- returns NULL without clustering when it is not granted by then, and once the partition is clustered how long the
-- lock was waited for.
CREATE OR REPLACE FUNCTION hive.cluster_account_operations_partition( _partition REGCLASS, _lock_timeout INTERVAL )
RETURNS INTERVAL
AS
$function$
DECLARE
  __lock_timeout TEXT := current_setting( 'lock_timeout' );
  __lock_requested TIMESTAMPTZ;
  __lock_wait INTERVAL;
BEGIN
  IF NOT EXISTS( SELECT 1 FROM pg_inherits WHERE inhparent = 'hafd.account_operations'::regclass AND inhrelid = _partition ) THEN
    RAISE EXCEPTION '% is no partition of hafd.account_operations', _partition;
  END IF;
  IF _lock_timeout IS NULL OR _lock_timeout <= interval '0' THEN
    RAISE EXCEPTION 'The lock timeout of a CLUSTER of a partition of hafd.account_operations must be positive, not %', _lock_timeout;
  END IF;

  BEGIN
    PERFORM set_config( 'lock_timeout', ceil( EXTRACT( EPOCH FROM _lock_timeout ) * 1000 )::BIGINT::TEXT, TRUE );
    __lock_requested := clock_timestamp();
    EXECUTE format( 'LOCK TABLE %s IN ACCESS EXCLUSIVE MODE', _partition );
    __lock_wait := clock_timestamp() - __lock_requested;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM set_config( 'lock_timeout', __lock_timeout, TRUE );
    RETURN NULL;
  END;
  PERFORM set_config( 'lock_timeout', __lock_timeout, TRUE );

  EXECUTE format( 'CLUSTER %s', _partition );
  -- CLUSTER counts its rows in reltuples; the inserts of the transactions that committed before the lock was granted
  -- are counted once their sessions report their statistics, about a second later, and are then part of the next tail
  PERFORM hive.record_account_operations_partition_order(
      _partition, hive.account_operations_partition_inserts( _partition )
    , ( SELECT GREATEST( reltuples, 0 )::BIGINT FROM pg_class WHERE oid = _partition ) );
  RETURN __lock_wait;
END;
$function$
LANGUAGE plpgsql VOLATILE
;

-- The age of the newest irreversible block HAF holds: how far hived's writes lag behind the chain while it is live.
CREATE OR REPLACE FUNCTION hive.irreversible_head_age()
RETURNS INTERVAL
AS
$function$
  SELECT now() - b.created_at FROM hafd.hive_state hs JOIN hafd.blocks b ON b.num = hs.consistent_block LIMIT 1;
$function$
LANGUAGE sql STABLE
;

-- Splits partition _partition of the partitioned hafd.account_operations into _parts partitions of about the same
-- number of rows, at account-id quantiles of a sample of it, in the caller's transaction, and returns them. Each part
-- is written, in (account_id, account_op_seq_no) order, into a new table with a CHECK constraint of its bounds and
-- gets the partition's indexes (hive.account_operations_partition_index_commands) before it replaces the partition, so
-- that each attach is a catalog change, as in hive.attach_account_operations_ranges. ATTACH PARTITION would check the
-- table's foreign keys by scanning each part, so they are dropped for the swap and added again NOT VALID, on a server
-- that keeps them (hive.account_operations_keeps_foreign_keys): below PostgreSQL 18 they are not added again.
-- The table is locked in SHARE mode from the start, so its writes, hived's among them, wait for the whole split, while
-- its reads go on until the swap at the end, which locks it ACCESS EXCLUSIVE.
CREATE OR REPLACE FUNCTION hive.split_account_operations_partition( _partition REGCLASS, _parts INTEGER )
RETURNS SETOF REGCLASS
AS
$function$
DECLARE
  __name TEXT;
  __owner TEXT;
  __options TEXT[];
  __bounds TEXT[];
  __lower INTEGER;
  __upper INTEGER;
  __splits INTEGER[];
  __pages BIGINT;
  __referenced TEXT;
  __fks RECORD;
  __fk_names TEXT[] := '{}';
  __fk_definitions TEXT[] := '{}';
  __part INTEGER;
  __part_lower INTEGER;
  __part_upper INTEGER;
  __table TEXT;
  __tables TEXT[] := '{}';
  __lowers INTEGER[] := '{}';
  __uppers INTEGER[] := '{}';
  __rows BIGINT[] := '{}';
  __count BIGINT;
  __index RECORD;
  __commands TEXT[];
  __statement TEXT;
  __start_time TIMESTAMP := clock_timestamp();
BEGIN
  IF NOT hive.is_account_operations_partitioned() THEN
    RAISE EXCEPTION 'hafd.account_operations is not partitioned';
  END IF;
  IF _parts IS NULL OR _parts < 2 THEN
    RAISE EXCEPTION 'A partition of hafd.account_operations is split into at least 2 parts, not %', _parts;
  END IF;
  SELECT c.relname, pg_get_userbyid( c.relowner ), c.reloptions
       , regexp_match( pg_get_expr( c.relpartbound, c.oid ), '^FOR VALUES FROM \((\S+)\) TO \((\S+)\)$' )
  INTO __name, __owner, __options, __bounds
  FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
  WHERE i.inhparent = 'hafd.account_operations'::regclass AND i.inhrelid = _partition;
  IF NOT FOUND THEN
    RAISE EXCEPTION '% is no partition of hafd.account_operations', _partition;
  END IF;
  IF __bounds IS NULL THEN
    RAISE EXCEPTION 'The default partition of hafd.account_operations is not split: the next reorder empties it';
  END IF;
  IF to_regclass( 'hafd.account_operations_reorder_steps' ) IS NOT NULL THEN
    RAISE EXCEPTION 'A reorder of hafd.account_operations is in progress (state %)', COALESCE( hive.account_operations_copyback_state(), 'none' );
  END IF;
  __lower := NULLIF( __bounds[1], 'MINVALUE' )::INTEGER;
  __upper := NULLIF( __bounds[2], 'MAXVALUE' )::INTEGER;

  -- the tables the foreign keys reference first, before any lock on hafd.account_operations, as hived's transactions
  -- write them before it: taken later, they would wait for a transaction of hived that waits for this one
  FOR __referenced IN
    SELECT DISTINCT confrelid::REGCLASS::TEXT FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' ORDER BY 1
  LOOP
    EXECUTE format( 'LOCK TABLE %s IN SHARE ROW EXCLUSIVE MODE', __referenced );
  END LOOP;
  LOCK TABLE hafd.account_operations IN SHARE MODE;

  __pages := pg_relation_size( _partition ) / current_setting( 'block_size' )::BIGINT;
  -- SYSTEM sampling reads whole pages: about 10000 of them, or all of a small partition
  EXECUTE format(
      'SELECT array_agg( DISTINCT bound ORDER BY bound ) FROM unnest(
         ( SELECT percentile_disc( ARRAY( SELECT generate_series( 1, %s - 1 )::FLOAT8 / %s ) ) WITHIN GROUP ( ORDER BY account_id )
           FROM %s TABLESAMPLE SYSTEM ( %s ) ) ) AS bound
       WHERE bound IS NOT NULL AND bound > $1',
      _parts, _parts, _partition, LEAST( 100, 100.0 * 10000 / GREATEST( __pages, 1 ) ) )
  INTO __splits USING COALESCE( __lower, -2147483648 );
  IF COALESCE( cardinality( __splits ), 0 ) = 0 THEN
    RAISE EXCEPTION 'Partition % of hafd.account_operations holds the rows of one account at most, which one partition holds', _partition;
  END IF;

  FOR __part IN 0 .. cardinality( __splits ) LOOP
    __part_lower := CASE WHEN __part = 0 THEN __lower ELSE __splits[ __part ] END;
    __part_upper := CASE WHEN __part = cardinality( __splits ) THEN __upper ELSE __splits[ __part + 1 ] END;
    __table := __name || '_' || __part;
    EXECUTE format( 'CREATE TABLE hafd.%I ( LIKE hafd.account_operations, CONSTRAINT %I CHECK ( %s ) )', __table, __table || '_bounds'
      , COALESCE( NULLIF( concat_ws( ' AND ', 'account_id >= ' || __part_lower, 'account_id < ' || __part_upper ), '' ), 'TRUE' ) );
    EXECUTE format( 'INSERT INTO hafd.%I SELECT * FROM %s WHERE %s ORDER BY account_id, account_op_seq_no', __table, _partition
      , COALESCE( NULLIF( concat_ws( ' AND ', 'account_id >= ' || __part_lower, 'account_id < ' || __part_upper ), '' ), 'TRUE' ) );
    GET DIAGNOSTICS __count = ROW_COUNT;

    FOR __index IN
      SELECT ic.index_constraint_name, ic.command FROM hafd.indexes_constraints ic
      WHERE ic.table_name = 'hafd.account_operations' AND NOT ic.is_foreign_key AND ( ic.is_constraint OR ic.is_index ) AND ic.status = 'created'
      ORDER BY NOT ic.is_constraint, ic.index_constraint_name
    LOOP
      __commands := hive.account_operations_partition_index_commands( format( 'hafd.%I', __table )::REGCLASS, __index.index_constraint_name, __index.command );
      FOREACH __statement IN ARRAY COALESCE( __commands, '{}' ) LOOP
        EXECUTE __statement;
      END LOOP;
    END LOOP;
    IF hive.is_account_operations_partition_index_built( format( 'hafd.%I', __table )::REGCLASS, 'hive_account_operations_uq1' ) THEN
      EXECUTE format( 'ALTER TABLE hafd.%I CLUSTER ON %I', __table
        , hive.account_operations_partition_index_name( format( 'hafd.%I', __table )::REGCLASS, 'hive_account_operations_uq1' ) );
    END IF;
    EXECUTE format( 'ALTER TABLE hafd.%I OWNER TO %I', __table, __owner );
    IF __options IS NOT NULL THEN
      EXECUTE format( 'ALTER TABLE hafd.%I SET ( %s )', __table, array_to_string( __options, ', ' ) );
    END IF;

    __tables := __tables || __table;
    __lowers := __lowers || __part_lower;
    __uppers := __uppers || __part_upper;
    __rows := __rows || __count;
  END LOOP;

  EXECUTE format( 'SELECT count(*) FROM %s', _partition ) INTO __count;
  IF ( SELECT sum( r ) FROM unnest( __rows ) r ) IS DISTINCT FROM __count THEN
    RAISE EXCEPTION 'The parts of partition % of hafd.account_operations do not hold its rows', _partition;
  END IF;

  FOR __fks IN
    SELECT conname, pg_get_constraintdef( oid ) AS definition, convalidated FROM pg_constraint
    WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' ORDER BY conname
  LOOP
    __fk_names := __fk_names || __fks.conname::TEXT;
    __fk_definitions := __fk_definitions || ( __fks.definition || CASE WHEN __fks.convalidated THEN ' NOT VALID' ELSE '' END );
    EXECUTE format( 'ALTER TABLE hafd.account_operations DROP CONSTRAINT %I', __fks.conname );
  END LOOP;

  EXECUTE format( 'ALTER TABLE hafd.account_operations DETACH PARTITION %s', _partition );
  EXECUTE format( 'DROP TABLE %s', _partition );
  DELETE FROM hafd.account_operations_clustered_partitions WHERE partition_name = __name;
  FOR __part IN 1 .. cardinality( __tables ) LOOP
    EXECUTE format( 'ALTER TABLE hafd.account_operations ATTACH PARTITION hafd.%I FOR VALUES FROM ( %s ) TO ( %s )'
      , __tables[ __part ], COALESCE( __lowers[ __part ]::TEXT, 'MINVALUE' ), COALESCE( __uppers[ __part ]::TEXT, 'MAXVALUE' ) );
    EXECUTE format( 'ALTER TABLE hafd.%I DROP CONSTRAINT %I', __tables[ __part ], __tables[ __part ] || '_bounds' );
    -- each part was created and filled by this transaction, so its count of inserted rows is its rows
    PERFORM hive.record_account_operations_partition_order( format( 'hafd.%I', __tables[ __part ] )::REGCLASS, __rows[ __part ], __rows[ __part ] );
  END LOOP;
  IF hive.account_operations_keeps_foreign_keys() THEN
    FOR __part IN 1 .. cardinality( __fk_names ) LOOP
      EXECUTE format( 'ALTER TABLE hafd.account_operations ADD CONSTRAINT %I %s', __fk_names[ __part ], __fk_definitions[ __part ] );
    END LOOP;
  ELSIF cardinality( __fk_names ) > 0 THEN
    RAISE WARNING 'Not adding the foreign keys % of hafd.account_operations again: PostgreSQL % takes no NOT VALID foreign key on a partitioned table'
      , array_to_string( __fk_names, ', ' ), current_setting( 'server_version' );
  END IF;

  RAISE NOTICE 'Split partition % of hafd.account_operations into % partitions of % rows in % seconds'
    , __name, cardinality( __tables ), array_to_string( __rows, ', ' ), EXTRACT( EPOCH FROM clock_timestamp() - __start_time );
  RETURN QUERY SELECT format( 'hafd.%I', t )::REGCLASS FROM unnest( __tables ) t;
END;
$function$
LANGUAGE plpgsql VOLATILE
;
