CREATE OR REPLACE PROCEDURE test_hived_test_given()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT NOT EXISTS ( SELECT 1 FROM hive.disable_insert_autovacuum_of_irreversible( '3 s' ) )
    , 'hive.disable_insert_autovacuum_of_irreversible should report no table as locked when no other session locks one';
END;
$BODY$
;

-- runs between test_hived_test_given and test_hived_test_when, while insert autovacuum is off
CREATE OR REPLACE PROCEDURE haf_admin_test_when()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT (
        SELECT array_agg( relname::TEXT ORDER BY relname )
        FROM pg_class
        WHERE relnamespace = 'hafd'::REGNAMESPACE
          AND reloptions @> ARRAY['autovacuum_vacuum_insert_threshold=-1']
    ) = ARRAY[ 'account_operations_default', 'blocks', 'operations', 'transactions' ]
    , 'hive.disable_insert_autovacuum_of_irreversible should turn insert autovacuum off for the tables hived vacuums during a massive sync';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE test_hived_test_when()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT NOT EXISTS ( SELECT 1 FROM hive.restore_insert_autovacuum_of_irreversible( '3 s' ) )
    , 'hive.restore_insert_autovacuum_of_irreversible should report no table as locked when no other session locks one';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT NOT EXISTS (
        SELECT 1
        FROM pg_class, unnest( reloptions ) AS opt
        WHERE relnamespace = 'hafd'::REGNAMESPACE
          AND opt LIKE 'autovacuum_vacuum_insert_threshold=%'
    ), 'hive.restore_insert_autovacuum_of_irreversible should bring insert autovacuum back';

    ASSERT (
        SELECT array_agg( relname::TEXT ORDER BY relname )
        FROM pg_class
        WHERE relnamespace = 'hafd'::REGNAMESPACE
          AND reloptions @> ARRAY['autovacuum_vacuum_insert_scale_factor=0.005']
    ) = ARRAY[ 'account_operations_default', 'blocks', 'operations', 'transactions' ]
    , 'toggling insert autovacuum should keep the tables'' insert scale factor';

    ASSERT (
        SELECT array_agg( format( '%s:%s', table_name, vacuum_cmd ) ORDER BY table_name )
        FROM hive.massive_sync_vacuums()
        WHERE heap_pages >= 0
    ) = ARRAY[
          'account_operations_default:VACUUM (TRUNCATE false) hafd.account_operations_default'
        , 'blocks:VACUUM (FREEZE, TRUNCATE false) hafd.blocks'
        , 'operations:VACUUM (FREEZE, TRUNCATE false) hafd.operations'
        , 'transactions:VACUUM (FREEZE, TRUNCATE false) hafd.transactions'
    ], 'hive.massive_sync_vacuums should freeze operations, transactions and blocks and vacuum the partitions of account_operations';
END;
$BODY$
;

-- hived restores insert autovacuum at every start: with no table that has it off, it must not ALTER (and lock) any
CREATE OR REPLACE PROCEDURE test_hived_test_then()
    LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __pg_class_row_versions TEXT[];
BEGIN
    __pg_class_row_versions := ARRAY(
        SELECT format( '%s:%s', relname, xmin ) FROM pg_class
        WHERE relnamespace = 'hafd'::REGNAMESPACE AND relname IN ( SELECT table_name FROM hive.massive_sync_vacuums() )
        ORDER BY relname
    );

    ASSERT NOT EXISTS ( SELECT 1 FROM hive.restore_insert_autovacuum_of_irreversible( '3 s' ) )
    , 'hive.restore_insert_autovacuum_of_irreversible should report no table when none has insert autovacuum off';

    ASSERT __pg_class_row_versions = ARRAY(
        SELECT format( '%s:%s', relname, xmin ) FROM pg_class
        WHERE relnamespace = 'hafd'::REGNAMESPACE AND relname IN ( SELECT table_name FROM hive.massive_sync_vacuums() )
        ORDER BY relname
    ), 'hive.restore_insert_autovacuum_of_irreversible should not alter a table that has insert autovacuum on';

    ASSERT NOT EXISTS (
        SELECT 1 FROM pg_locks
        WHERE pid = pg_backend_pid() AND locktype = 'relation' AND mode = 'ShareUpdateExclusiveLock'
    ), 'hive.restore_insert_autovacuum_of_irreversible should take no table lock when no table has insert autovacuum off';
END;
$BODY$
;
