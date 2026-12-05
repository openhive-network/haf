-- hive.proc_restore_indexes of the partitioned hafd.account_operations with hive.account_operations_copyback = 'copy',
-- as hived runs it: the procedure returns once the table is staged, leaving the sort of its ranges to the caller;
-- two other sessions, as hived's streams, each claim a range at once (hive.start_account_operations_range_copy) and
-- fill its table by COPY ... FREEZE, one range after another; the procedure, CALLed again, attaches the sorted ranges
-- as the table's partitions instead of copying them back, and builds the indexes on each partition and attaches them.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    CREATE EXTENSION IF NOT EXISTS pg_visibility;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 1, 15000 ) i;
    COMMIT;
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 15001, 30000 ) i;
    COMMIT;

    CREATE TABLE public.account_operations_before AS SELECT * FROM hafd.account_operations;
    CREATE TABLE public.relation_before AS
    SELECT oid, reltype, relacl::text FROM pg_class WHERE oid = 'hafd.account_operations'::regclass;
    CREATE TABLE public.copy(
          state_after_stage TEXT
        , claimed_at_once INTEGER
        , refused_with_fk TEXT
        , ranges INTEGER
        , copied BIGINT
        , state_after_copy TEXT
    );
END;
$BODY$
;

-- Starts the copy of the next range on the dblink connection _copier, in a transaction left open; returns its
-- table, or NULL with the transaction ended when no range is left. The rows of the range are written, sorted by
-- its source query, to a file the server then reads in place of hived's stream from another connection.
CREATE OR REPLACE FUNCTION public.start_range_copy( _copier TEXT )
    RETURNS TEXT
    LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __range RECORD;
BEGIN
    PERFORM dblink_exec( _copier, 'BEGIN' );
    SELECT * INTO __range FROM dblink( _copier, 'SELECT arg, source_query, target_table FROM hive.start_account_operations_range_copy()' )
        AS r( arg BIGINT, source_query TEXT, target_table TEXT );
    IF __range.arg IS NULL THEN
        PERFORM dblink_exec( _copier, 'ROLLBACK' );
        RETURN NULL;
    END IF;
    EXECUTE format( 'COPY ( %s ) TO %L (FORMAT binary)', __range.source_query, '/tmp/haf_range_copy_test_' || _copier || '.bin' );
    RETURN format( '%s %s', __range.arg, __range.target_table );
END;
$BODY$
;

-- Fills the range _range ('<arg> <table>') that public.start_range_copy started on _copier, ends it and commits; returns its rows.
CREATE OR REPLACE FUNCTION public.end_range_copy( _copier TEXT, _range TEXT )
    RETURNS BIGINT
    LANGUAGE plpgsql
AS
$BODY$
DECLARE
    __file TEXT := '/tmp/haf_range_copy_test_' || _copier || '.bin';
    __rows BIGINT;
BEGIN
    __rows := split_part( dblink_exec( _copier, format( 'COPY %s FROM PROGRAM %L (FORMAT binary, FREEZE)'
        , split_part( _range, ' ', 2 ), format( 'cat %1$s && rm %1$s', __file ) ) ), ' ', 2 )::BIGINT;
    PERFORM * FROM dblink( _copier, format( 'SELECT hive.end_account_operations_range_copy( %s, %s )', split_part( _range, ' ', 1 ), __rows ) ) AS t( r TEXT );
    PERFORM dblink_exec( _copier, 'COMMIT' );
    RETURN __rows;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __connection TEXT := format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' ), split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) );
    __first TEXT;
    __second TEXT;
    __ranges INTEGER := 0;
    __copied BIGINT := 0;
BEGIN
    PERFORM set_config( 'hive.account_operations_copyback', 'copy', FALSE );
    -- staged in many ranges, a few pages each, as hive.proc_restore_indexes would stage a large table
    PERFORM hive.prepare_account_operations_reorder( 4, _copy => TRUE );
    COMMIT;
    CALL hive.proc_do_account_operations_reorder_steps( 'stage' );
    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
    INSERT INTO public.copy( state_after_stage ) VALUES ( hive.account_operations_copyback_state() );
    COMMIT;

    PERFORM dblink_connect( 'copier1', __connection );
    PERFORM dblink_connect( 'copier2', __connection );
    LOOP
        __first := public.start_range_copy( 'copier1' );
        __second := public.start_range_copy( 'copier2' );
        -- releases the staged ranges this session read for the files, which ending a copy drops, as hived's
        -- streams read them in statements of their own
        COMMIT;
        IF __first IS NOT NULL AND __second IS NOT NULL THEN
            UPDATE public.copy SET claimed_at_once = GREATEST( claimed_at_once, 2 )
            WHERE split_part( __first, ' ', 1 ) <> split_part( __second, ' ', 1 );
        END IF;
        IF __first IS NOT NULL THEN
            __copied := __copied + public.end_range_copy( 'copier1', __first );
            __ranges := __ranges + 1;
        END IF;
        IF __second IS NOT NULL THEN
            __copied := __copied + public.end_range_copy( 'copier2', __second );
            __ranges := __ranges + 1;
        END IF;
        EXIT WHEN __first IS NULL AND __second IS NULL;
    END LOOP;
    PERFORM dblink_disconnect( 'copier1' );
    PERFORM dblink_disconnect( 'copier2' );
    UPDATE public.copy SET ranges = __ranges, copied = __copied, state_after_copy = hive.account_operations_copyback_state();
    COMMIT;

    -- attaching a partition checks the table's foreign keys by scanning it, so the attach refuses to run with one
    CREATE TABLE public.attach_test_accounts( id INTEGER PRIMARY KEY );
    ALTER TABLE hafd.account_operations ADD CONSTRAINT account_operations_attach_test_fk FOREIGN KEY ( account_id ) REFERENCES public.attach_test_accounts( id ) NOT VALID;
    BEGIN
        PERFORM hive.attach_account_operations_ranges();
    EXCEPTION WHEN raise_exception THEN
        UPDATE public.copy SET refused_with_fk = SQLERRM;
    END;
    ALTER TABLE hafd.account_operations DROP CONSTRAINT account_operations_attach_test_fk;
    COMMIT;

    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __copy RECORD;
    __line TEXT;
    __plan TEXT;
BEGIN
    SELECT * INTO __copy FROM public.copy;
    ASSERT __copy.state_after_stage = 'copying', 'hive.proc_restore_indexes did not leave the sort of the ranges to its caller';
    ASSERT __copy.claimed_at_once = 2, 'Two sessions did not copy two ranges at once';
    ASSERT __copy.ranges > 2, 'The table was not copied in several ranges';
    ASSERT __copy.copied = 30000, 'The ranges were copied with a wrong number of rows';
    ASSERT __copy.state_after_copy = 'sorted', 'The copied ranges do not await their attach';
    ASSERT __copy.refused_with_fk LIKE '%has foreign keys%', 'The attach did not refuse to run with a foreign key';

    ASSERT ( SELECT relkind FROM pg_class WHERE oid = 'hafd.account_operations'::regclass ) = 'p', 'hafd.account_operations is not partitioned';
    ASSERT ( SELECT count(*) FROM hive.account_operations_leaves() ) = __copy.ranges + 1,
        'The sorted ranges are not the partitions of hafd.account_operations, beside its default one';
    ASSERT NOT EXISTS( SELECT 1 FROM hafd.account_operations_default ), 'Rows were left in the default partition';
    ASSERT NOT EXISTS(
        ( SELECT * FROM public.account_operations_before EXCEPT ALL SELECT * FROM hafd.account_operations )
        UNION ALL
        ( SELECT * FROM hafd.account_operations EXCEPT ALL SELECT * FROM public.account_operations_before )
    ), 'The rows of hafd.account_operations changed';
    ASSERT test.is_account_operations_physically_ordered(), 'A partition of hafd.account_operations is not physically ordered by (account_id, account_op_seq_no)';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_leaves() l, pg_visibility_map( l ) v WHERE NOT v.all_frozen ),
        'COPY FREEZE left pages of a partition not all-frozen in the visibility map';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_leaves() l, pg_check_frozen( l ) ), 'COPY FREEZE left rows of a partition not frozen';
    ASSERT NOT EXISTS(
        SELECT oid, reltype, relacl::text FROM pg_class WHERE oid = 'hafd.account_operations'::regclass
        EXCEPT
        SELECT * FROM public.relation_before
    ), 'hafd.account_operations was replaced or lost its grants';

    ASSERT NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = 'hafd.account_operations' AND is_foreign_key = FALSE AND status != 'created' ),
        'Not every index of hafd.account_operations was restored';
    ASSERT ( SELECT pg_get_constraintdef( oid ) FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND conname = 'hive_account_operations_uq1' )
         = 'UNIQUE (account_id, account_op_seq_no) INCLUDE (op_type_id)', 'hive_account_operations_uq1 is not the partitioned table''s unique constraint';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_index WHERE indrelid = 'hafd.account_operations'::regclass AND NOT indisvalid ),
        'An index of hafd.account_operations is not valid: a partition lacks its index';
    ASSERT NOT EXISTS(
        SELECT 1 FROM hive.account_operations_leaves() l
        WHERE NOT EXISTS( SELECT 1 FROM pg_constraint c WHERE c.conrelid = l AND c.contype = 'u' AND c.conparentid <> 0
                            AND c.conname = hive.account_operations_partition_index_name( l, 'hive_account_operations_uq1' ) )
           OR NOT EXISTS( SELECT 1 FROM pg_class i JOIN pg_inherits h ON h.inhrelid = i.oid
                          WHERE h.inhparent = 'hafd.hive_account_operations_account_id_op_type_id_idx'::regclass
                            AND i.relname = hive.account_operations_partition_index_name( l, 'hive_account_operations_account_id_op_type_id_idx' ) ) ),
        'A partition lacks its own attached index of hive_account_operations_uq1 or hive_account_operations_account_id_op_type_id_idx';
    ASSERT test.is_account_operations_clustered(), 'A partition is not clustered on its index of hive_account_operations_uq1';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE relnamespace = 'hafd'::regnamespace AND relname LIKE 'account\_operations\_reorder\_%' ),
        'The reorder left its tables behind';
    ASSERT hive.account_operations_copyback_state() IS NULL, 'A reorder is still recorded after the restore';

    ASSERT ( SELECT count(*) FROM hive.irreversible_account_operations_view ) = 30000,
        'hive.irreversible_account_operations_view does not read the partitions';
    -- an account's history is read from its partition alone
    FOR __line IN EXECUTE 'EXPLAIN SELECT op_type_id FROM hafd.account_operations WHERE account_id = 42 ORDER BY account_op_seq_no DESC LIMIT 10' LOOP
        __plan := concat_ws( E'\n', __plan, __line );
    END LOOP;
    ASSERT ( SELECT count(*) FROM regexp_matches( __plan, ' on account_operations_\S+', 'g' ) ) = 1,
        format( 'The history of one account is not read from one partition: %s', __plan );

    -- a new account, past every account of the replay, goes to the last partition, and the unique key holds
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    VALUES ( 1000000, 1000000, 1, 1000001, 1 );
    ASSERT ( SELECT tableoid::regclass::text FROM hafd.account_operations WHERE account_id = 1000000 )
         = ( SELECT c.oid::regclass::text FROM pg_class c WHERE c.oid IN ( SELECT hive.account_operations_leaves() )
             AND pg_get_expr( c.relpartbound, c.oid ) LIKE '%TO (MAXVALUE)' ),
        'A new account did not go to the last partition';
    BEGIN
        INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
        VALUES ( 42, 42, ( SELECT account_op_seq_no FROM hafd.account_operations WHERE account_id = 42 LIMIT 1 ), 1000002, 1 );
        ASSERT FALSE, 'A duplicate (account_id, account_op_seq_no) was accepted';
    EXCEPTION WHEN unique_violation THEN
    END;
END;
$BODY$
;
