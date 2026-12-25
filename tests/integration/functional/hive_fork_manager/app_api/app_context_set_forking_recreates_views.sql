CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __transaction hafd.transactions%ROWTYPE;
    __operation hafd.operations%ROWTYPE;
BEGIN
    INSERT INTO hafd.operation_types
    VALUES ( 1, 'OP 1', FALSE )
    ;

    INSERT INTO hafd.blocks
    VALUES ( 1, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
    ;

    INSERT INTO hafd.accounts( id, name, block_num )
    VALUES ( 5, 'initminer', 1 )
    ;

    INSERT INTO hafd.transactions
    VALUES ( 1, 0::SMALLINT, '\xDEED10', 101, 100, '2016-06-22 19:10:21-07'::timestamp, '\xBEEF', NULL )
    ;

    INSERT INTO hafd.operations
    VALUES ( hafd.operation_id( 1, 0 ), 0, 1, 0, '{"message":"IRREVERSIBLE"}'::jsonb )
    ;

    PERFORM hive.end_massive_sync( 1 );

    __transaction = ( 2, 0::SMALLINT, '\xDEED20', 101, 100, '2016-06-22 19:10:24-07'::timestamp, '\xBEEF', NULL );
    __operation = ( hafd.operation_id( 2, 0 ), 0, 1, 0, '{"message":"REVERSIBLE"}'::jsonb, NULL );
    PERFORM hive.push_block(
          ( 2, '\xBADD20', '\xCAFE20', '2016-06-22 19:10:24-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
        , ARRAY[ __transaction ]
        , NULL
        , ARRAY[ __operation ]
        , NULL
        , NULL
        , NULL
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA alice_app;
    -- the views of a schema that read a table of reversible blocks
    CREATE OR REPLACE FUNCTION alice_app.views_reading_reversible( _schema TEXT )
        RETURNS TEXT[]
        LANGUAGE sql
        STABLE
    AS
    $$
        SELECT COALESCE( array_agg( DISTINCT v.relname::TEXT ORDER BY v.relname::TEXT ), '{}' )
        FROM pg_class v
        JOIN pg_rewrite r ON r.ev_class = v.oid
        JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid AND d.refclassid = 'pg_class'::regclass
        JOIN pg_class t ON t.oid = d.refobjid
        WHERE v.relnamespace = _schema::regnamespace
          AND t.relnamespace = 'hafd'::regnamespace
          AND t.relname LIKE '%\_reversible';
    $$;

    CREATE SCHEMA alice_single;
    PERFORM hive.app_create_context( 'single', _schema => 'alice_single', _is_forking => FALSE );
    CREATE SCHEMA alice_group_a;
    PERFORM hive.app_create_context( 'group_a', _schema => 'alice_group_a', _is_forking => FALSE );
    CREATE SCHEMA alice_group_b;
    PERFORM hive.app_create_context( 'group_b', _schema => 'alice_group_b', _is_forking => FALSE );
    -- forking since its creation: what the views of a switched context have to match
    CREATE SCHEMA alice_reference;
    PERFORM hive.app_create_context( 'reference', _schema => 'alice_reference', _is_forking => TRUE );

    PERFORM hive.app_next_block( 'single' );
    PERFORM hive.app_next_block( ARRAY[ 'group_a', 'group_b' ] );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_context_set_forking( 'single' );
    PERFORM hive.app_context_set_forking( ARRAY[ 'group_a', 'group_b' ] );

    -- to the block that is still reversible
    PERFORM hive.app_next_block( 'single' );
    PERFORM hive.app_next_block( ARRAY[ 'group_a', 'group_b' ] );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __context TEXT;
    __views TEXT[];
    __messages TEXT[];
BEGIN
    ASSERT 'operations_view' = ANY( alice_app.views_reading_reversible( 'alice_reference' ) )
        , 'operations_view of a forking context reads no reversible table';

    FOREACH __context IN ARRAY ARRAY[ 'single', 'group_a', 'group_b' ] LOOP
        ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = __context ) = 2
            , format( '%s did not get the reversible block', __context );

        __views := alice_app.views_reading_reversible( 'alice_' || __context );
        ASSERT __views = alice_app.views_reading_reversible( 'alice_reference' )
            , format( 'Views of %s reading reversible tables after set_forking: %s', __context, __views );

        EXECUTE format( 'SELECT array_agg( body_value->>''message'' ORDER BY id ) FROM alice_%s.operations_view', __context ) INTO __messages;
        ASSERT __messages = ARRAY[ 'IRREVERSIBLE', 'REVERSIBLE' ]
            , format( 'operations_view of %s shows %s after set_forking', __context, __messages );
    END LOOP;
END;
$BODY$
;
