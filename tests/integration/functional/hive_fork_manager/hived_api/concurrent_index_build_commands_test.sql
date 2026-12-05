-- hive.concurrent_index_build_commands, by which hived's index monitor builds an index without blocking the table's
-- writes: of the partitioned hafd.account_operations, which PostgreSQL indexes concurrently only partition by
-- partition, each partition's index is built CONCURRENTLY, but for one already built, after dropping an invalid one
-- a failed build left, and then the table's index attaches them; of another table, the command gets CONCURRENTLY.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();
    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 1, 20000 ) i;
    COMMIT;
    CALL hive.proc_reorder_account_operations( 4 );
    -- without reordering the table again
    PERFORM hive.restore_indexes( 'hafd.account_operations' );

    -- one partition has the index already, another an invalid one, as a failed CREATE INDEX CONCURRENTLY leaves it
    CREATE INDEX hive_account_operations_test_idx_p0 ON hafd.account_operations_p0 ( op_type_id, account_id );
    CREATE INDEX hive_account_operations_test_idx_p1 ON hafd.account_operations_p1 ( op_type_id, account_id );
    UPDATE pg_index SET indisvalid = FALSE WHERE indexrelid = 'hafd.hive_account_operations_test_idx_p1'::regclass;
    CREATE TABLE public.prebuilt AS SELECT 'hafd.hive_account_operations_test_idx_p0'::regclass::OID AS index;
    CREATE TABLE public.commands( n SERIAL, command TEXT );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __command TEXT;
BEGIN
    INSERT INTO public.commands( command )
    SELECT c FROM hive.concurrent_index_build_commands( 'hafd.account_operations', 'hive_account_operations_test_idx'
        , 'CREATE INDEX hive_account_operations_test_idx ON hafd.account_operations USING btree (op_type_id, account_id)' ) c;
    COMMIT;

    -- in order, as the monitor runs them, but in this transaction, which a CONCURRENTLY build would wait for
    FOR __command IN SELECT command FROM public.commands ORDER BY n LOOP
        EXECUTE replace( __command, ' CONCURRENTLY', '' );
    END LOOP;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __partitions INTEGER := ( SELECT count(*) FROM hive.account_operations_leaves() );
BEGIN
    ASSERT __partitions > 3, 'hafd.account_operations was not partitioned in many ranges';
    ASSERT ( SELECT array_agg( command ORDER BY n ) FROM public.commands WHERE command LIKE 'DROP INDEX%' )
         = ARRAY[ 'DROP INDEX CONCURRENTLY hafd.hive_account_operations_test_idx_p1' ],
        'The invalid index a failed build left was not dropped, alone';
    ASSERT ( SELECT count(*) FROM public.commands WHERE command LIKE 'CREATE INDEX CONCURRENTLY % ON hafd.account_operations\_%' ) = __partitions - 1,
        'Each partition but the one that has the index did not get a concurrent build';
    ASSERT NOT EXISTS( SELECT 1 FROM public.commands WHERE command LIKE '%hive\_account\_operations\_test\_idx\_p0 %' ),
        'The index a partition already has was built again';
    ASSERT ( SELECT command FROM public.commands ORDER BY n DESC LIMIT 1 )
         = 'CREATE INDEX hive_account_operations_test_idx ON hafd.account_operations USING btree (op_type_id, account_id)',
        'The table''s index is not built last, without CONCURRENTLY, to attach the partitions'' ones';

    ASSERT ( SELECT indisvalid FROM pg_index WHERE indexrelid = 'hafd.hive_account_operations_test_idx'::regclass ),
        'The index of hafd.account_operations is not valid';
    ASSERT ( SELECT count(*) FROM pg_inherits WHERE inhparent = 'hafd.hive_account_operations_test_idx'::regclass ) = __partitions,
        'The index of hafd.account_operations did not attach an index of every partition';
    ASSERT EXISTS( SELECT 1 FROM pg_inherits h JOIN public.prebuilt p ON p.index = h.inhrelid
                   WHERE h.inhparent = 'hafd.hive_account_operations_test_idx'::regclass ),
        'The index a partition already had was not attached';

    ASSERT ( SELECT array_agg( c ) FROM hive.concurrent_index_build_commands( 'hafd.operations', 'hive_operations_test_idx'
               , 'CREATE INDEX hive_operations_test_idx ON hafd.operations USING btree (op_type_id)' ) c )
         = ARRAY[ 'CREATE INDEX CONCURRENTLY hive_operations_test_idx ON hafd.operations USING btree (op_type_id)' ],
        'The index of a plain table is not built by one CREATE INDEX CONCURRENTLY';
END;
$BODY$
;
