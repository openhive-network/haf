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
    VALUES
           ( 1, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
         , ( 2, '\xBADD20', '\xCAFE20', '2016-06-22 19:10:24-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
    ;

    INSERT INTO hafd.accounts( id, name, block_num )
    VALUES (5, 'initminer', 1)
    ;

    PERFORM hive.end_massive_sync( 2 );

    -- a table registered while its non-forking context is attached
    CREATE SCHEMA A;
    PERFORM hive.app_create_context( 'context', _schema => 'a', _is_forking => FALSE );
    CREATE TABLE A.table1( id INT ) INHERITS( a.context );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_next_block( 'context' );
    INSERT INTO A.table1( id ) VALUES ( 1 ), ( 2 ), ( 3 );
    UPDATE A.table1 SET id = 20 WHERE id = 2;
    DELETE FROM A.table1 WHERE id = 3;

    ASSERT NOT EXISTS ( SELECT 1 FROM pg_trigger WHERE tgrelid = 'a.table1'::regclass AND NOT tgisinternal )
        , 'A table of a non-forking context has triggers';
    ASSERT NOT EXISTS ( SELECT 1 FROM hafd.shadow_a_table1 )
        , 'Edits of a non-forking context left rows for hive.context_back_from_fork to revert';

    PERFORM hive.app_context_set_forking( 'context' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT ( SELECT array_agg( id ORDER BY id ) FROM A.table1 ) = ARRAY[ 1, 20 ]
        , 'set_forking reverted the edits made while non-forking';
    ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = 'context' ) = 1, 'set_forking moved the context';

    -- forking now: the triggers are back and record edits
    INSERT INTO A.table1( id ) VALUES ( 4 );
    ASSERT ( SELECT COUNT(*) FROM hafd.shadow_a_table1 ) = 1, 'The forking context does not record edits';
END;
$BODY$
;
