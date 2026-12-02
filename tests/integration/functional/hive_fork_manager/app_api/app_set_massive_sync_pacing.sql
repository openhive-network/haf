CREATE OR REPLACE PROCEDURE alice_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA alice_app;
    PERFORM hive.app_create_context( _name => 'alice_ctx', _schema => 'alice_app' );
    PERFORM hive.app_create_context( _name => 'alice_other_ctx', _schema => 'alice_app' );

    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) IS NULL
        , 'A new context is registered for massive sync pacing';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', 3000000 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE bob_test_error()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_clear_massive_sync_pacing( 'alice_ctx' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) = 3000000
        , 'The maximum lead is not stored, or Bob cleared it';
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_other_ctx' ) IS NULL
        , 'Another context got registered';

    PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', 0 );
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) IS NULL
        , 'A maximum lead of 0 does not clear the registration';

    PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', 1000 );
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) = 1000, 'The maximum lead is not changed';
    PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', NULL );
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) IS NULL
        , 'A NULL maximum lead does not clear the registration';

    PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', 1000 );
    PERFORM hive.app_clear_massive_sync_pacing( 'alice_ctx' );
    ASSERT ( SELECT massive_sync_max_lead FROM hafd.contexts WHERE name = 'alice_ctx' ) IS NULL
        , 'hive.app_clear_massive_sync_pacing does not clear the registration';

    BEGIN
        PERFORM hive.app_set_massive_sync_pacing( 'alice_ctx', -1 );
        ASSERT FALSE, 'A negative maximum lead was accepted';
    EXCEPTION WHEN raise_exception THEN
    END;

    BEGIN
        PERFORM hive.app_set_massive_sync_pacing( 'no_such_ctx', 1000 );
        ASSERT FALSE, 'A nonexistent context was accepted';
    EXCEPTION WHEN raise_exception THEN
    END;
END;
$BODY$
;
