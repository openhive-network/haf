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
    PERFORM hive.app_create_context( _name => 'paced_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'unpaced_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'unstarted_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'detached_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'live_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'massive_stage_ctx', _schema => 'test_app' );

    PERFORM hive.app_set_massive_sync_pacing( 'paced_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'live_ctx', 1000 );

    UPDATE hafd.contexts SET current_block_num = 5000 WHERE name IN ( 'paced_ctx', 'detached_ctx', 'live_ctx' );
    UPDATE hafd.contexts SET current_block_num = 7000 WHERE name = 'unpaced_ctx';
    UPDATE hafd.contexts SET current_block_num = 9500, loop.current_stage = hive.stage( 'massive', 100, 1000 ) WHERE name = 'massive_stage_ctx';
    UPDATE hafd.contexts SET loop.current_stage = hafd.live_stage() WHERE name = 'live_ctx';
    UPDATE hafd.contexts_attachment SET is_attached = FALSE WHERE context_id = ( SELECT id FROM hafd.contexts WHERE name = 'detached_ctx' );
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
    SELECT array_agg( format( '%s:%s:%s:%s', c.name, c.current_block_num, COALESCE( c.max_lead_blocks::TEXT, '-' ), c.head_block ) )
    INTO __rows
    FROM hive.massive_sync_contexts() c;

    ASSERT __rows = ARRAY[ 'unstarted_ctx:0:-:10000', 'detached_ctx:5000:-:10000', 'paced_ctx:5000:1000:10000', 'unpaced_ctx:7000:-:10000', 'massive_stage_ctx:9500:-:10000' ]
        , format( 'hived does not read exactly the contexts that are not live, attached or detached, the furthest behind first: %s', __rows );

    ASSERT ( SELECT array_agg( p.name ) FROM hive.massive_sync_pacing_contexts() p ) = ARRAY[ 'paced_ctx' ]
        , 'The paced contexts are not those of hive.massive_sync_contexts() that registered a maximum lead';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_clear_massive_sync_pacing( 'paced_ctx' );
    ASSERT ( SELECT max_lead_blocks IS NULL FROM hive.massive_sync_contexts() WHERE name = 'paced_ctx' )
        , 'A context whose registration was cleared is not listed as unpaced';

    UPDATE hafd.contexts SET loop.current_stage = hafd.live_stage() WHERE name = 'unpaced_ctx';
    ASSERT NOT EXISTS ( SELECT 1 FROM hive.massive_sync_contexts() WHERE name = 'unpaced_ctx' )
        , 'A context that switched to its live stage is still listed';

    UPDATE hafd.hive_state SET consistent_block = 12000;
    ASSERT ( SELECT bool_and( head_block = 12000 ) FROM hive.massive_sync_contexts() )
        , 'The head is not the block committed by hive.end_massive_sync';
END;
$BODY$
;
