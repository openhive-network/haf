CREATE OR REPLACE PROCEDURE test_hived_test_given()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.disable_insert_autovacuum_of_irreversible();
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
    ) = ARRAY[ 'account_operations', 'blocks', 'operations', 'transactions' ]
    , 'hive.disable_insert_autovacuum_of_irreversible should turn insert autovacuum off for the tables hived vacuums during a massive sync';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE test_hived_test_when()
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.restore_insert_autovacuum_of_irreversible();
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
    ) = ARRAY[ 'account_operations', 'blocks', 'operations', 'transactions' ]
    , 'toggling insert autovacuum should keep the tables'' insert scale factor';

    ASSERT (
        SELECT array_agg( format( '%s:%s', table_name, vacuum_cmd ) ORDER BY table_name )
        FROM hive.massive_sync_vacuums()
        WHERE heap_pages >= 0
    ) = ARRAY[
          'account_operations:VACUUM (TRUNCATE false) hafd.account_operations'
        , 'blocks:VACUUM (FREEZE, TRUNCATE false) hafd.blocks'
        , 'operations:VACUUM (FREEZE, TRUNCATE false) hafd.operations'
        , 'transactions:VACUUM (FREEZE, TRUNCATE false) hafd.transactions'
    ], 'hive.massive_sync_vacuums should freeze operations, transactions and blocks and vacuum account_operations';
END;
$BODY$
;
