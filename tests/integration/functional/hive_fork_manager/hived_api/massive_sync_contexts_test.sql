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
    PERFORM hive.app_create_context( _name => 'bulk_stage_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'restoring_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'finalizing_ctx', _schema => 'test_app' );

    PERFORM hive.app_set_massive_sync_pacing( 'paced_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'live_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'bulk_stage_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'restoring_ctx', 1000 );
    PERFORM hive.app_set_massive_sync_pacing( 'finalizing_ctx', 1000 );

    -- hivemind's stages: it restores its indexes when it enters MASSIVE_WITH_INDEXES near the head
    UPDATE hafd.contexts
    SET stages = ARRAY[ hive.stage( 'MASSIVE_WITHOUT_INDEXES', 3000000, 1000 ), hive.stage( 'MASSIVE_WITH_INDEXES', 2000000, 1000 ), hafd.live_stage() ]
      , current_block_num = 6000
    WHERE name IN ( 'bulk_stage_ctx', 'restoring_ctx' );
    UPDATE hafd.contexts SET loop.current_stage = hive.stage( 'MASSIVE_WITHOUT_INDEXES', 3000000, 1000 ) WHERE name = 'bulk_stage_ctx';
    UPDATE hafd.contexts SET loop.current_stage = hive.stage( 'MASSIVE_WITH_INDEXES', 2000000, 1000 ) WHERE name = 'restoring_ctx';
    UPDATE hafd.contexts SET current_block_num = 8000, is_finalizing = TRUE WHERE name = 'finalizing_ctx';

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
    SELECT array_agg( format( '%s:%s:%s:%s:%s:%s', c.name, c.current_block_num, COALESCE( c.max_lead_blocks::TEXT, '-' ), c.head_block
                            , COALESCE( c.stage, '-' ), c.processing_blocks ) )
    INTO __rows
    FROM hive.massive_sync_contexts() c;

    ASSERT __rows = ARRAY[
          'unstarted_ctx:0:-:10000:-:t'
        , 'detached_ctx:5000:-:10000:-:t'
        , 'paced_ctx:5000:1000:10000:-:t'
        , 'bulk_stage_ctx:6000:1000:10000:MASSIVE_WITHOUT_INDEXES:t'
        , 'restoring_ctx:6000:1000:10000:MASSIVE_WITH_INDEXES:f'
        , 'unpaced_ctx:7000:-:10000:-:t'
        , 'finalizing_ctx:8000:1000:10000:-:f'
        , 'massive_stage_ctx:9500:-:10000:massive:t' ]
        , format( 'hived does not read exactly the contexts that are not live, attached or detached, the furthest behind first, with whether they process blocks: %s', __rows );

    ASSERT ( SELECT array_agg( p.name ) FROM hive.massive_sync_pacing_contexts() p ) = ARRAY[ 'paced_ctx', 'bulk_stage_ctx' ]
        , 'The paced contexts are not those of hive.massive_sync_contexts() that registered a maximum lead and process blocks';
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

    UPDATE hafd.contexts SET is_finalizing = FALSE WHERE name = 'finalizing_ctx';
    ASSERT ( SELECT processing_blocks FROM hive.massive_sync_contexts() WHERE name = 'finalizing_ctx' )
        , 'A context that stopped finalizing is not processing blocks';

    UPDATE hafd.contexts SET last_active_at = '2026-01-02 03:04:05' WHERE name = 'bulk_stage_ctx';
    ASSERT ( SELECT last_active_at = '2026-01-02 03:04:05'::TIMESTAMP FROM hive.massive_sync_contexts() WHERE name = 'bulk_stage_ctx' )
        , 'The context is not listed with when its application last moved it';

    UPDATE hafd.hive_state SET consistent_block = 12000;
    ASSERT ( SELECT bool_and( head_block = 12000 ) FROM hive.massive_sync_contexts() )
        , 'The head is not the block committed by hive.end_massive_sync';
END;
$BODY$
;
