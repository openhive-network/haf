-- hive.proc_restore_indexes of the partitioned hafd.account_operations, as hived runs it with a helper
-- (hive.proc_help_restore_indexes), after a restore interrupted once the sorted ranges were attached as partitions and
-- one partition had its index of hive_account_operations_uq1: it neither reorders the table again nor builds that
-- index again, and builds the others per partition. Then a second massive sync appends rows, a new account's among
-- them, to the partitions; its restore replaces them by the newly sorted ranges, and the foreign keys are restored.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 1, 30000 ) i;
    COMMIT;

    -- interrupted: staged and sorted in many ranges, attached, and one partition's index built
    CALL hive.proc_stage_and_sort_account_operations( 4 );
    PERFORM hive.attach_account_operations_ranges();
    COMMIT;
    PERFORM pg_advisory_lock( hive.account_operations_cluster_index_lock_key() );
    ASSERT hive.restore_next_account_operations_partition_index(), 'No partition index of hive_account_operations_uq1 was built';
    COMMIT;
    PERFORM pg_advisory_unlock( hive.account_operations_cluster_index_lock_key() );

    CREATE TABLE public.partitions_before AS SELECT l::OID AS partition FROM hive.account_operations_leaves() l;
    CREATE TABLE public.index_before AS
    SELECT i.indexrelid AS index FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
    WHERE c.relnamespace = 'hafd'::regnamespace AND c.relname LIKE 'hive\_account\_operations\_uq1\_p%';
    CREATE TABLE public.restore( state_after_interrupt TEXT, partitions_kept BOOLEAN, index_kept BOOLEAN, partition_indexes_built_apart BOOLEAN );
    INSERT INTO public.restore( state_after_interrupt ) VALUES ( hive.account_operations_copyback_state() );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    PERFORM pg_advisory_lock( hive.index_restore_lock_key( 'hafd.account_operations' ) );
    PERFORM dblink_connect( 'helper', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    PERFORM dblink_send_query( 'helper', 'CALL hive.proc_help_restore_indexes( ''hafd.account_operations'' )' );

    CALL hive.proc_restore_indexes( 'hafd.account_operations' );

    -- raises the helper's error, if it failed
    PERFORM * FROM dblink_get_result( 'helper' ) AS t( status TEXT );
    PERFORM * FROM dblink_get_result( 'helper' ) AS t( status TEXT );
    PERFORM pg_advisory_unlock( hive.index_restore_lock_key( 'hafd.account_operations' ) );
    PERFORM dblink_disconnect( 'helper' );

    UPDATE public.restore SET
          partitions_kept = NOT EXISTS( SELECT l::OID FROM hive.account_operations_leaves() l EXCEPT SELECT partition FROM public.partitions_before )
        , index_kept = EXISTS( SELECT 1 FROM public.index_before b JOIN pg_index i ON i.indexrelid = b.index AND i.indisvalid )
        -- named as they are built per partition, not by the statement on the table, which names them by their columns
        , partition_indexes_built_apart = NOT EXISTS(
              SELECT 1 FROM hive.account_operations_leaves() l
              WHERE NOT EXISTS( SELECT 1 FROM pg_inherits h JOIN pg_class c ON c.oid = h.inhrelid
                                WHERE h.inhparent = 'hafd.hive_account_operations_account_id_op_type_id_idx'::regclass
                                  AND c.relname = hive.account_operations_partition_index_name( l, 'hive_account_operations_account_id_op_type_id_idx' ) ) );
    COMMIT;

    -- the next massive sync: rows of the replay's accounts go to their partitions, a new account's to the last one
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT CASE WHEN i % 10 = 0 THEN 500 ELSE ( i * 7919 ) % 97 END, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 30001, 40000 ) i;
    COMMIT;
    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
    -- the keys the foreign keys of hafd.account_operations reference
    CALL hive.proc_restore_indexes( 'hafd.accounts' );
    CALL hive.proc_restore_indexes( 'hafd.operations' );
    PERFORM hive.restore_foreign_keys( 'hafd.account_operations' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __restore RECORD;
BEGIN
    SELECT * INTO __restore FROM public.restore;
    ASSERT __restore.state_after_interrupt = 'attached', 'The interrupted restore did not record its attached ranges';
    ASSERT __restore.partitions_kept, 'The restore reordered the attached partitions again';
    ASSERT __restore.index_kept, 'The restore built the partition index it had built again';
    ASSERT __restore.partition_indexes_built_apart, 'The partitions'' indexes were not built one by one';

    ASSERT NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = 'hafd.account_operations' AND status != 'created' ),
        'Not every index or foreign key of hafd.account_operations was restored';
    ASSERT ( SELECT count(*) FROM hafd.account_operations ) = 40000, 'Rows were lost or duplicated';
    ASSERT ( SELECT count(*) FROM hafd.account_operations WHERE account_id = 500 ) = 1000, 'The new account''s rows were lost';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_leaves() l WHERE l::OID IN ( SELECT partition FROM public.partitions_before )
                                                                       AND l <> 'hafd.account_operations_default'::regclass ),
        'The second restore did not replace the partitions by its sorted ranges';
    ASSERT NOT EXISTS( SELECT 1 FROM hafd.account_operations_default ), 'Rows were left in the default partition';
    ASSERT test.is_account_operations_physically_ordered(), 'A partition of hafd.account_operations is not physically ordered by (account_id, account_op_seq_no)';
    ASSERT test.is_account_operations_clustered(), 'A partition is not clustered on its index of hive_account_operations_uq1';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_index WHERE indrelid = 'hafd.account_operations'::regclass AND NOT indisvalid ),
        'An index of hafd.account_operations is not valid';
    ASSERT ( SELECT count(*) FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' AND NOT convalidated ) = 3,
        'The foreign keys of hafd.account_operations were not restored NOT VALID';
    ASSERT NOT EXISTS( SELECT 1 FROM hive.account_operations_leaves() l
                       WHERE ( SELECT count(*) FROM pg_constraint WHERE conrelid = l AND contype = 'f' ) <> 3 ),
        'A partition lacks the foreign keys of hafd.account_operations';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE relnamespace = 'hafd'::regnamespace AND relname LIKE 'account\_operations\_reorder\_%' ),
        'The reorder left its tables behind';
END;
$BODY$
;
