CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    -- 10000 is the head committed by hive.end_massive_sync; 12000 becomes it later
    INSERT INTO hafd.blocks
    VALUES
          ( 10000, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
        , ( 12000, '\xBADD12', '\xCAFE12', '2016-06-22 19:10:24-07'::timestamp, 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 )
    ;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 10000 );
    UPDATE hafd.hive_state SET consistent_block = 10000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'lagging_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'unstarted_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'detached_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'live_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'massive_stage_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'unregistered_ctx', _schema => 'test_app' );

    PERFORM hive.app_set_massive_sync_pacing( 'lagging_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'unstarted_ctx', 2000 );
    PERFORM hive.app_set_massive_sync_pacing( 'detached_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'live_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'massive_stage_ctx', 3000 );

    UPDATE hafd.contexts SET current_block_num = 5000 WHERE name IN ( 'lagging_ctx', 'live_ctx' );
    UPDATE hafd.contexts SET current_block_num = 9500, loop.current_stage = hive.stage( 'massive', 100, 1000 ) WHERE name = 'massive_stage_ctx';
    UPDATE hafd.contexts SET loop.current_stage = hafd.live_stage() WHERE name = 'live_ctx';
    -- an application runs its massive sync detached, as hive.app_next_iteration leaves a context in a massive stage
    PERFORM hive.app_context_detach( 'detached_ctx' );
    PERFORM hive.app_set_current_block_num( 'detached_ctx', 6000 );
    UPDATE hafd.contexts SET loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 ) WHERE name = 'detached_ctx';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE test_hived_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __rows TEXT[];
BEGIN
    SELECT array_agg( format( '%s:%s:%s:%s', p.name, p.current_block_num, p.max_lead_blocks, p.head_block ) ORDER BY p.current_block_num, p.name )
    INTO __rows
    FROM hive.massive_sync_pacing_contexts() p;

    ASSERT __rows = ARRAY[ 'unstarted_ctx:0:2000:10000', 'lagging_ctx:5000:1000:10000', 'detached_ctx:6000:1000:10000', 'massive_stage_ctx:9500:3000:10000' ]
        , format( 'hived does not read exactly the registered contexts that are not live, attached or detached: %s', __rows );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_clear_massive_sync_pacing( 'lagging_ctx' );
    ASSERT NOT EXISTS ( SELECT 1 FROM hive.massive_sync_pacing_contexts() WHERE name = 'lagging_ctx' )
        , 'A cleared registration is still paced';

    UPDATE hafd.hive_state SET consistent_block = 12000;
    ASSERT ( SELECT head_block FROM hive.massive_sync_pacing_contexts() WHERE name = 'unstarted_ctx' ) = 12000
        , 'The head is not the block committed by hive.end_massive_sync';
END;
$BODY$
;
