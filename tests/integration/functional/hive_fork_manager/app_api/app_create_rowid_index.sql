CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    INSERT INTO hafd.operation_types
    VALUES
           ( 0, 'OP 0', FALSE )
         , ( 1, 'OP 1', FALSE )
         , ( 2, 'OP 2', FALSE )
         , ( 3, 'OP 3', TRUE )
    ;

    INSERT INTO hafd.blocks
    VALUES ( 1, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
    ;

    INSERT INTO hafd.accounts( id, name, block_num )
    VALUES (5, 'initminer', 1)
    ;

    PERFORM hive.end_massive_sync( 1 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA alice_app;
    PERFORM hive.app_create_context( 'alice_ctx', _schema => 'alice_app', _is_forking => FALSE );
    CREATE TABLE alice_app.prebuilt( id INT ) INHERITS( alice_app.alice_ctx );
    CREATE TABLE alice_app.invalid( id INT ) INHERITS( alice_app.alice_ctx );
    CREATE TABLE alice_app.not_built( id INT ) INHERITS( alice_app.alice_ctx );
    CREATE TABLE alice_app.not_registered( id INT, hive_rowid BIGINT );
    CREATE TABLE alice_app.prebuilt_index( oid OID );

    PERFORM hive.app_next_block( 'alice_ctx' );
    INSERT INTO alice_app.prebuilt( id ) VALUES ( 1 ), ( 2 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    -- the index a failed or cancelled CREATE INDEX CONCURRENTLY leaves
    CREATE INDEX idx_alice_app_invalid_row_id ON alice_app.invalid( hive_rowid );
    UPDATE pg_index SET indisvalid = FALSE WHERE indexrelid = 'alice_app.idx_alice_app_invalid_row_id'::regclass;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_create_rowid_index( 'alice_ctx', 'alice_app', 'prebuilt' );
    INSERT INTO alice_app.prebuilt_index SELECT 'alice_app.idx_alice_app_prebuilt_row_id'::regclass;
    PERFORM hive.app_create_rowid_index( 'alice_ctx', 'alice_app', 'prebuilt' );
    ASSERT ( SELECT oid FROM alice_app.prebuilt_index ) = 'alice_app.idx_alice_app_prebuilt_row_id'::regclass
        , 'A second call rebuilt the index';

    PERFORM hive.app_context_set_forking( 'alice_ctx' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE bob_test_error()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_create_rowid_index( 'alice_ctx', 'alice_app', 'not_built' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __table TEXT;
BEGIN
    ASSERT hive.app_is_forking( 'alice_ctx' ), 'The context is not forking';
    ASSERT ( SELECT oid FROM alice_app.prebuilt_index ) = 'alice_app.idx_alice_app_prebuilt_row_id'::regclass
        , 'set_forking rebuilt the pre-built index';
    FOREACH __table IN ARRAY ARRAY[ 'prebuilt', 'invalid', 'not_built' ] LOOP
        ASSERT ( SELECT i.indisvalid FROM pg_index i
                 WHERE i.indexrelid = to_regclass( format( 'alice_app.idx_alice_app_%s_row_id', __table ) )
                   AND i.indrelid = format( 'alice_app.%I', __table )::regclass
               ), format( 'No valid rowid index on %s after set_forking', __table );
    END LOOP;

    BEGIN
        PERFORM hive.app_create_rowid_index( 'alice_ctx', 'alice_app', 'not_registered' );
        ASSERT FALSE, 'A table not registered in the context was accepted';
    EXCEPTION WHEN raise_exception THEN
    END;

    BEGIN
        PERFORM hive.app_create_rowid_index( 'no_such_ctx', 'alice_app', 'not_built' );
        ASSERT FALSE, 'A nonexistent context was accepted';
    EXCEPTION WHEN raise_exception THEN
    END;

    -- forking/non-forking/forking with one index built ahead and two not
    PERFORM hive.app_context_set_non_forking( 'alice_ctx' );
    ASSERT NOT EXISTS ( SELECT 1 FROM pg_class WHERE relname LIKE 'idx_alice_app_%_row_id' )
        , 'set_non_forking left a rowid index';

    PERFORM hive.app_create_rowid_index( 'alice_ctx', 'alice_app', 'not_built' );
    UPDATE alice_app.prebuilt_index SET oid = 'alice_app.idx_alice_app_not_built_row_id'::regclass;
    PERFORM hive.app_context_set_forking( 'alice_ctx' );

    ASSERT ( SELECT oid FROM alice_app.prebuilt_index ) = 'alice_app.idx_alice_app_not_built_row_id'::regclass
        , 'set_forking rebuilt the index built ahead';
    ASSERT ( SELECT COUNT(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
             WHERE c.relname LIKE 'idx_alice_app_%_row_id' AND i.indisvalid ) = 3
        , 'Not every rowid index is back after the second set_forking';
    ASSERT ( SELECT COUNT(*) FROM alice_app.prebuilt ) = 2, 'The switches lost rows';
END;
$BODY$
;
