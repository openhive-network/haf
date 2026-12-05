-- hive.split_account_operations_partition of a partition of hafd.account_operations that live sync appended rows to,
-- with the table's indexes and its foreign keys, NOT VALID, in place: the partition is replaced by partitions of its range that hold
-- its rows in order, each with its indexes and the foreign keys, tracked as ordered, and new rows go to them.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 997, ( i * 7919 ) % 997, i, i, i % 50 FROM generate_series( 1, 30000 ) i;
    COMMIT;

    CALL hive.proc_stage_and_sort_account_operations( 4 );
    PERFORM hive.attach_account_operations_ranges();
    COMMIT;
    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
    COMMIT;

    -- rows live sync appended to the partition of account 5, out of order
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT 5, 5, 100000 - i, 100000 + i, 1 FROM generate_series( 1, 200 ) i;
    COMMIT;

    -- the keys the foreign keys of hafd.account_operations reference; the keys are restored NOT VALID, so the
    -- rows need no accounts or operations
    CALL hive.proc_restore_indexes( 'hafd.accounts' );
    CALL hive.proc_restore_indexes( 'hafd.operations' );
    PERFORM hive.restore_foreign_keys( 'hafd.account_operations' );
    COMMIT;

    CREATE TABLE public.split( partition OID, name TEXT, bounds TEXT, rows BIGINT, parts OID[] );
    INSERT INTO public.split( partition, name, bounds, rows )
    SELECT c.oid, c.relname, pg_get_expr( c.relpartbound, c.oid ), ( SELECT count(*) FROM hafd.account_operations WHERE tableoid = c.oid )
    FROM pg_class c WHERE c.oid = ( SELECT tableoid FROM hafd.account_operations WHERE account_id = 5 LIMIT 1 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    UPDATE public.split SET parts = ( SELECT array_agg( p::OID ) FROM hive.split_account_operations_partition( partition::REGCLASS, 3 ) p );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __split RECORD;
BEGIN
    SELECT * INTO __split FROM public.split;
    ASSERT cardinality( __split.parts ) = 3, format( 'The partition was split into %s parts, not 3', cardinality( __split.parts ) );
    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE oid = __split.partition ), 'The split partition was left behind';
    ASSERT ( SELECT array_agg( l::OID ORDER BY l::OID ) FROM hive.account_operations_leaves() l WHERE l::OID = ANY( __split.parts ) )
         = ( SELECT array_agg( p ORDER BY p ) FROM unnest( __split.parts ) p ), 'A part is not a partition of hafd.account_operations';
    ASSERT ( SELECT count(*) FROM hafd.account_operations WHERE tableoid = ANY( __split.parts ) ) = __split.rows,
        'The parts do not hold the rows of the split partition';
    ASSERT ( SELECT count(*) FROM hafd.account_operations ) = 30200, 'Rows were lost or duplicated';
    ASSERT NOT EXISTS( SELECT 1 FROM unnest( __split.parts ) p WHERE NOT EXISTS( SELECT 1 FROM hafd.account_operations WHERE tableoid = p ) ),
        'A part is empty';
    -- the parts cover the split partition's range, one after another
    ASSERT ( SELECT substring( pg_get_expr( relpartbound, oid ) FROM 'FROM \((\S+)\) TO' ) FROM pg_class WHERE oid = __split.parts[1] )
         = substring( __split.bounds FROM 'FROM \((\S+)\) TO' ), 'The first part does not start at the split partition''s lower bound';
    ASSERT ( SELECT substring( pg_get_expr( relpartbound, oid ) FROM 'TO \((\S+)\)' ) FROM pg_class WHERE oid = __split.parts[3] )
         = substring( __split.bounds FROM 'TO \((\S+)\)' ), 'The last part does not end at the split partition''s upper bound';
    ASSERT NOT EXISTS( SELECT 1 FROM generate_series( 1, 2 ) i, pg_class a, pg_class b
                       WHERE a.oid = __split.parts[ i ] AND b.oid = __split.parts[ i + 1 ]
                         AND substring( pg_get_expr( a.relpartbound, a.oid ) FROM 'TO \((\S+)\)' )
                             IS DISTINCT FROM substring( pg_get_expr( b.relpartbound, b.oid ) FROM 'FROM \((\S+)\) TO' ) ),
        'Two parts leave a gap';
    ASSERT test.is_account_operations_physically_ordered(), 'A part is not in order';
    ASSERT test.is_account_operations_clustered(), 'A part is not clustered on its index of hive_account_operations_uq1';
    ASSERT NOT EXISTS( SELECT 1 FROM unnest( __split.parts ) p
                       WHERE NOT hive.is_account_operations_partition_index_built( p::REGCLASS, 'hive_account_operations_uq1' )
                          OR NOT hive.is_account_operations_partition_index_built( p::REGCLASS, 'hive_account_operations_account_id_op_type_id_idx' ) ),
        'A part lacks an index of hafd.account_operations built for it';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_index WHERE indrelid = ANY( __split.parts ) AND NOT indisvalid ), 'An index of a part is not valid';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_constraint WHERE conrelid = ANY( __split.parts ) AND contype = 'c' ), 'A part kept its bounds constraint';
    ASSERT ( SELECT count(*) FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' AND NOT convalidated ) = 3,
        'The foreign keys of hafd.account_operations were not added again NOT VALID';
    ASSERT NOT EXISTS( SELECT 1 FROM unnest( __split.parts ) p WHERE ( SELECT count(*) FROM pg_constraint WHERE conrelid = p AND contype = 'f' ) <> 3 ),
        'A part lacks the foreign keys of hafd.account_operations';
    ASSERT ( SELECT array_agg( relid::OID ORDER BY relid::OID ) FROM hive.account_operations_partition_tails() WHERE relid::OID = ANY( __split.parts ) AND tail_rows = 0 )
         = ( SELECT array_agg( p ORDER BY p ) FROM unnest( __split.parts ) p ), 'A part is not tracked as ordered';
    ASSERT NOT EXISTS( SELECT 1 FROM hafd.account_operations_clustered_partitions WHERE partition_name = __split.name ), 'The split partition is still tracked';

    ALTER TABLE hafd.account_operations DROP CONSTRAINT hive_account_operations_fk_1;
    ALTER TABLE hafd.account_operations DROP CONSTRAINT hive_account_operations_fk_2;
    ALTER TABLE hafd.account_operations DROP CONSTRAINT hive_account_operations_fk_3;
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id ) VALUES ( 5, 5, 200000, 200000, 1 );
    ASSERT ( SELECT tableoid FROM hafd.account_operations WHERE account_id = 5 AND account_op_seq_no = 200000 ) = ANY( __split.parts ),
        'A new row of an account of the split partition did not go to a part';

    BEGIN
        PERFORM hive.split_account_operations_partition( 'hafd.account_operations_default'::REGCLASS, 2 );
        ASSERT FALSE, 'The default partition was split';
    EXCEPTION WHEN raise_exception THEN
        NULL;
    END;
END;
$BODY$
;
