-- The unclustered tail of each partition of hafd.account_operations: none right after the reorder attached the
-- partitions, the rows inserted since into the partition of their account afterwards. The partition whose tail passes
-- the threshold is the one to re-cluster; its CLUSTER gives up when it does not get its lock in time, and once it
-- runs it puts the partition back in order and leaves it no tail.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 997, ( i * 7919 ) % 997, i, i, i % 50 FROM generate_series( 1, 30000 ) i;
    COMMIT;

    CALL hive.proc_stage_and_sort_account_operations( 4 );
    PERFORM hive.attach_account_operations_ranges();
    COMMIT;
    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    CREATE TABLE public.tails_after_attach AS SELECT * FROM hive.account_operations_partition_tails();
    CREATE TABLE public.partitions_after_attach AS SELECT l::OID AS relid FROM hive.account_operations_leaves() l;

    -- live sync appends rows of account 5 to its partition, out of order
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT 5, 5, 100000 - i, 100000 + i, 1 FROM generate_series( 1, 2000 ) i;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __partition REGCLASS := ( SELECT tableoid::REGCLASS FROM hafd.account_operations WHERE account_id = 5 LIMIT 1 );
    __candidates RECORD;
    __lock_wait INTERVAL;
BEGIN
    ASSERT ( SELECT count(*) FROM public.partitions_after_attach ) > 3, 'The reorder attached too few partitions for the test';
    ASSERT NOT EXISTS( SELECT relid FROM public.partitions_after_attach EXCEPT SELECT relid::OID FROM public.tails_after_attach ),
        'A partition attached by the reorder is not tracked';
    ASSERT NOT EXISTS( SELECT 1 FROM public.tails_after_attach WHERE tail_rows <> 0 ), 'A partition has a tail right after its reorder';
    ASSERT ( SELECT sum( ordered_rows ) FROM public.tails_after_attach ) = 30000, 'The tracked partitions do not hold the reordered rows';

    ASSERT ( SELECT tail_rows FROM hive.account_operations_partition_tails() WHERE relid = __partition ) = 2000,
        'The rows inserted into the partition are not its tail';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_partition_tails() WHERE relid <> __partition AND tail_rows <> 0 ),
        'A partition no row was inserted into has a tail';
    ASSERT NOT test.is_account_operations_physically_ordered(), 'The inserted rows are in order, which the test needs out of it';

    SELECT array_agg( relid ) AS relids INTO __candidates FROM hive.account_operations_partitions_to_cluster( 10, 1000 );
    ASSERT __candidates.relids = ARRAY[ __partition ], format( 'The partition to cluster is not the one with the tail: %s', __candidates.relids );
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_partitions_to_cluster( 10, 2001 ) ), 'A tail below the minimum rows passes';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_partitions_to_cluster( 1000000, 1 ) ), 'A tail below the minimum percent passes';

    -- a reader that holds the partition makes the CLUSTER give up at its lock timeout
    PERFORM dblink_connect( 'reader', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    PERFORM dblink_exec( 'reader', 'BEGIN' );
    PERFORM dblink_exec( 'reader', format( 'LOCK TABLE %s IN ACCESS SHARE MODE', __partition ) );
    ASSERT hive.cluster_account_operations_partition( __partition, interval '100 milliseconds' ) IS NULL,
        'The CLUSTER did not give up while a reader held the partition';
    ASSERT current_setting( 'lock_timeout' ) = '0', 'The CLUSTER left its lock timeout set';
    PERFORM dblink_exec( 'reader', 'COMMIT' );
    PERFORM dblink_disconnect( 'reader' );

    __lock_wait := hive.cluster_account_operations_partition( __partition, interval '1 second' );
    ASSERT __lock_wait >= interval '0' AND __lock_wait < interval '1 second', format( 'The CLUSTER did not run, or reports a lock wait of %s', __lock_wait );
    ASSERT test.is_account_operations_physically_ordered(), 'The clustered partition is not in order';
    ASSERT ( SELECT tail_rows FROM hive.account_operations_partition_tails() WHERE relid = __partition ) = 0,
        'The clustered partition is left with a tail';
    ASSERT ( SELECT ordered_rows FROM hive.account_operations_partition_tails() WHERE relid = __partition )
         = ( SELECT count(*) FROM hafd.account_operations WHERE tableoid = __partition ),
        'The clustered partition does not record its rows';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_partitions_to_cluster( 10, 1000 ) ), 'A partition is left to cluster';

    BEGIN
        PERFORM hive.cluster_account_operations_partition( 'hafd.account_operations_reversible'::REGCLASS, interval '1 second' );
        ASSERT FALSE, 'A table that is no partition of hafd.account_operations was clustered';
    EXCEPTION WHEN raise_exception THEN
        NULL;
    END;
END;
$BODY$
;
