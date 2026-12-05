CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    -- inserted in operation order, two transactions, as a replay leaves the table
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 1, 15000 ) i;
    COMMIT;
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 15001, 30000 ) i;
    COMMIT;

    CREATE TABLE public.account_operations_before AS SELECT * FROM hafd.account_operations;
    CREATE TABLE public.relation_before AS
    SELECT oid, reltype, relacl::text, reloptions::text FROM pg_class WHERE oid = 'hafd.account_operations'::regclass;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    -- left behind by an interrupted reorder. It is made here, not in given, because the update variant runs
    -- the update script, which drops an interrupted reorder's tables, between the steps
    CREATE UNLOGGED TABLE hafd.account_operations_reorder_sorted_7 ( LIKE hafd.account_operations );
    INSERT INTO hafd.account_operations_reorder_sorted_7 SELECT * FROM hafd.account_operations LIMIT 10;
    ALTER TABLE hafd.account_operations_reorder_sorted_7 OWNER TO hived_group;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE test_hived_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    -- a few pages per step, so the table is staged and sorted in many ranges, which become its partitions
    CALL hive.proc_reorder_account_operations( 4 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_error()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    CALL hive.proc_reorder_account_operations( 4 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_error()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    CALL hive.proc_reorder_account_operations( 0 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT ( SELECT count(*) FROM hafd.account_operations ) = 30000, 'Rows were lost or duplicated';
    ASSERT NOT EXISTS(
        ( SELECT * FROM public.account_operations_before EXCEPT ALL SELECT * FROM hafd.account_operations )
        UNION ALL
        ( SELECT * FROM hafd.account_operations EXCEPT ALL SELECT * FROM public.account_operations_before )
    ), 'The rows of hafd.account_operations changed';

    ASSERT test.is_account_operations_physically_ordered(), 'hafd.account_operations is not physically ordered by (account_id, account_op_seq_no)';

    -- the sorted ranges become the partitions, in one transaction, and cover every account_id
    ASSERT ( SELECT count(*) FROM hive.account_operations_leaves() ) > 2, 'The table was not partitioned in many ranges';
    ASSERT ( SELECT count( DISTINCT xmin::text ) FROM pg_class WHERE oid IN ( SELECT hive.account_operations_leaves() ) AND relname <> 'account_operations_default' ) = 1,
        'The sorted ranges were not attached in one transaction';
    ASSERT NOT EXISTS( SELECT 1 FROM hafd.account_operations_default ), 'Rows were left in the default partition';
    ASSERT ( SELECT string_agg( pg_get_expr( c.relpartbound, c.oid ), ' | ' ORDER BY c.relname ) FROM pg_class c
             WHERE c.oid IN ( SELECT hive.account_operations_leaves() ) AND c.relname IN ( 'account_operations_default', 'account_operations_p0' ) )
           ~ '^DEFAULT \| FOR VALUES FROM \(MINVALUE\) TO \(\d+\)$',
        'The first range does not start at MINVALUE';
    ASSERT ( SELECT pg_get_expr( c.relpartbound, c.oid ) FROM pg_class c
             WHERE c.oid IN ( SELECT hive.account_operations_leaves() ) AND c.relname <> 'account_operations_default'
             ORDER BY substring( c.relname FROM '\d+$' )::INTEGER DESC LIMIT 1 ) ~ 'TO \(MAXVALUE\)$',
        'The last range does not end at MAXVALUE';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_constraint WHERE contype = 'c' AND conrelid IN ( SELECT hive.account_operations_leaves() ) ),
        'The CHECK constraints of the ranges were left on the partitions';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE oid IN ( SELECT hive.account_operations_leaves() )
                         AND ( relpersistence <> 'p' OR pg_get_userbyid( relowner ) <> 'hived_group'
                               OR reloptions IS DISTINCT FROM ARRAY[ 'autovacuum_vacuum_insert_scale_factor=0.005' ] ) ),
        'A partition is not logged or lacks the owner or storage options of the default one';

    ASSERT NOT EXISTS(
        SELECT oid, reltype, relacl::text, reloptions::text FROM pg_class WHERE oid = 'hafd.account_operations'::regclass
        EXCEPT
        SELECT * FROM public.relation_before
    ), 'hafd.account_operations was replaced or lost its grants or options';

    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE relnamespace = 'hafd'::regnamespace AND relname LIKE 'account\_operations\_reorder\_%' ),
        'The reorder left its staging tables behind';

    ASSERT ( SELECT count(*) FROM hive.irreversible_account_operations_view ) = 30000,
        'hive.irreversible_account_operations_view does not read the reordered table';
END;
$BODY$
;
