-- The copy-back of hafd.account_operations (hive.account_operations_copyback = 'copy') on a session whose
-- idle_in_transaction_session_timeout, transaction_timeout and statement_timeout are far shorter than the
-- sort, as hived runs it under HAF's postgresql.conf: its transaction, started by hive.start_account_operations_copyback,
-- stays idle while this session sorts the ranges slowly, and still commits. The session's own settings are back
-- once the transaction ends.
-- On the plain hafd.account_operations of a database created before the table was partitioned (test.make_account_operations_plain).

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();
    PERFORM test.make_account_operations_plain();

    INSERT INTO hafd.account_operations( account_id, transacting_account_id, account_op_seq_no, operation_id, op_type_id )
    SELECT ( i * 7919 ) % 97, ( i * 7919 ) % 97, i, i, i % 50 FROM generate_series( 1, 20000 ) i;
    COMMIT;

    CREATE TABLE public.account_operations_before AS SELECT * FROM hafd.account_operations;
    CREATE TABLE public.idle_copyback(
          sorted_tables INTEGER
        , copied BIGINT
        , state_after_copy TEXT
        , idle_timeout_after TEXT
        , statement_timeout_after TEXT
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __tables TEXT[];
    __i INTEGER;
    __file TEXT;
    __status TEXT;
    __copied BIGINT := 0;
BEGIN
    PERFORM set_config( 'hive.account_operations_copyback', 'copy', FALSE );
    CALL hive.proc_restore_indexes( 'hafd.account_operations' );
    PERFORM hive.prepare_account_operations_reorder( 48 );
    COMMIT;
    CALL hive.proc_do_account_operations_reorder_steps( 'stage' );

    PERFORM dblink_connect( 'copier', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    PERFORM dblink_exec( 'copier', 'SET idle_in_transaction_session_timeout = ''1s''' );
    PERFORM dblink_exec( 'copier', 'SET statement_timeout = ''1s''' );
    IF current_setting( 'transaction_timeout', TRUE ) IS NOT NULL THEN
        PERFORM dblink_exec( 'copier', 'SET transaction_timeout = ''2s''' );
    END IF;

    PERFORM dblink_exec( 'copier', 'BEGIN' );
    __tables := ARRAY( SELECT t FROM dblink( 'copier', 'SELECT hive.start_account_operations_copyback()' ) AS r( t TEXT ) );
    INSERT INTO public.idle_copyback( sorted_tables ) VALUES ( cardinality( __tables ) );
    COMMIT;

    FOR __i IN 1 .. cardinality( __tables ) LOOP
        -- a sort longer than each timeout of the copier, idle in its transaction meanwhile
        PERFORM pg_sleep( 3 );
        PERFORM hive.do_account_operations_reorder_step( 'sort' );
        COMMIT;

        -- the server reads the file of the sorted table in place of hived's stream from another connection
        __file := '/tmp/haf_copyback_idle_timeout_test_' || __i || '.bin';
        EXECUTE format( 'COPY %s TO %L (FORMAT binary)', __tables[ __i ], __file );
        -- releases the sorted table, which the copy-back drops
        COMMIT;
        __status := dblink_exec( 'copier', format( 'COPY hafd.account_operations FROM PROGRAM %L (FORMAT binary, FREEZE)', format( 'cat %1$s && rm %1$s', __file ) ) );
        __copied := __copied + split_part( __status, ' ', 2 )::BIGINT;
    END LOOP;

    PERFORM pg_sleep( 3 );
    PERFORM * FROM dblink( 'copier', format( 'SELECT hive.end_account_operations_copyback( %s )', __copied ) ) AS t( r TEXT );
    PERFORM dblink_exec( 'copier', 'COMMIT' );

    UPDATE public.idle_copyback SET
          copied = __copied
        , state_after_copy = hive.account_operations_copyback_state()
        , idle_timeout_after = ( SELECT s FROM dblink( 'copier', 'SHOW idle_in_transaction_session_timeout' ) AS t( s TEXT ) )
        , statement_timeout_after = ( SELECT s FROM dblink( 'copier', 'SHOW statement_timeout' ) AS t( s TEXT ) );
    PERFORM dblink_disconnect( 'copier' );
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
    __copyback RECORD;
BEGIN
    SELECT * INTO __copyback FROM public.idle_copyback;
    ASSERT __copyback.sorted_tables > 1, 'The table was not staged in several ranges';
    ASSERT __copyback.copied = 20000, 'The copy-back copied a wrong number of rows';
    ASSERT __copyback.state_after_copy = 'copied', 'The copy-back was not recorded';
    ASSERT __copyback.idle_timeout_after = '1s', 'The copy-back changed the session''s idle_in_transaction_session_timeout beyond its transaction';
    ASSERT __copyback.statement_timeout_after = '1s', 'The copy-back changed the session''s statement_timeout beyond its transaction';

    ASSERT NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = 'hafd.account_operations' AND is_foreign_key = FALSE AND status != 'created' ),
        'Not every index of hafd.account_operations was restored';
    ASSERT NOT EXISTS(
        ( SELECT * FROM public.account_operations_before EXCEPT ALL SELECT * FROM hafd.account_operations )
        UNION ALL
        ( SELECT * FROM hafd.account_operations EXCEPT ALL SELECT * FROM public.account_operations_before )
    ), 'The rows of hafd.account_operations changed';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_class WHERE relnamespace = 'hafd'::regnamespace AND relname LIKE 'account\_operations\_reorder\_%' ),
        'The reorder left its tables behind';
END;
$BODY$
;
