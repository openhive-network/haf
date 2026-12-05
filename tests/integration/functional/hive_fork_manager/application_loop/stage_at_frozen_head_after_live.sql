-- hived replays to a stop block. A context whose last stage analysis ran during the replay measured its
-- distance to the estimated hive head, so its massive range ends at the stop block. When HAF goes LIVE
-- no block follows, yet the context reaching the head must take the stage hive.get_current_stage gives
-- it (live) within one iteration. A context held below the head by a dependency keeps its massive stage.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA A;
    PERFORM hive.app_create_context( _name => 'app', _schema => 'a', _stages => ARRAY[ hive.stage( 'MASSIVE', 1000, 10000 ), hafd.live_stage() ] );
    PERFORM hive.app_create_context( _name => 'parent', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 1000, 10000 ), hafd.live_stage() ] );
    PERFORM hive.app_create_context( _name => 'child', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 1000, 10000 ), hafd.live_stage() ] );
    PERFORM hive.app_register( 'parent_app', ARRAY[ 'parent' ] );
    PERFORM hive.app_register( 'child_app', ARRAY[ 'child' ] );
    PERFORM hive.app_add_dependency( 'child_app', 'parent_app' );

    CREATE TABLE A.stages( phase TEXT, context TEXT, stage TEXT, blocks_range TEXT );

    PERFORM hive.set_sync_state( 'REINDEX' );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 100 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    PERFORM hive.end_massive_sync( 100 );

    -- the hive head is far away while hived replays
    PERFORM test.install_mock_hive_get_estimated_hive_head_block();
    PERFORM test.set_head_block_num( 1000000 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE public.iterate( _phase TEXT, _context TEXT, _limit INTEGER = NULL )
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __blocks hive.blocks_range;
BEGIN
    CALL hive.app_next_iteration( ARRAY[ _context ], __blocks, _limit => _limit, _wait => FALSE );
    INSERT INTO A.stages VALUES ( _phase, _context, hive.get_current_stage_name( _context ), __blocks::TEXT );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __i INTEGER;
BEGIN
    FOR __i IN 1 .. 10 LOOP
        CALL public.iterate( 'replay', 'app' );
        CALL public.iterate( 'replay', 'parent', 50 );
        CALL public.iterate( 'replay', 'child' );
    END LOOP;
    ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = 'app' ) = 100, 'app did not reach the stop block';
    ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = 'child' ) = 50, 'child did not reach its parent';

    -- at the head while hived still replays
    CALL public.iterate( 'replay idle', 'app' );
    CALL public.iterate( 'replay idle', 'child' );

    PERFORM hive.set_sync_state( 'LIVE' );
    COMMIT;
    CALL public.iterate( 'live', 'app' );
    CALL public.iterate( 'live', 'child' );
    CALL public.iterate( 'live again', 'app' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __row RECORD;
BEGIN
    FOR __row IN SELECT * FROM A.stages WHERE phase IN ( 'replay', 'replay idle' ) AND context IN ( 'app', 'child' ) LOOP
        ASSERT __row.stage = 'MASSIVE', FORMAT( '%s while hived replays (%s): expected MASSIVE, got %s', __row.context, __row.blocks_range, __row.stage );
    END LOOP;

    SELECT * INTO __row FROM A.stages WHERE phase = 'live' AND context = 'app';
    ASSERT __row.blocks_range IS NOT DISTINCT FROM '(,)', 'app was given blocks past the stop block: ' || COALESCE( __row.blocks_range, 'NULL' );
    ASSERT __row.stage = 'live', 'app did not take the live stage in the first iteration after HAF went LIVE: ' || COALESCE( __row.stage, 'NULL' );
    ASSERT ( SELECT stage FROM A.stages WHERE phase = 'live again' AND context = 'app' ) = 'live', 'app left the live stage';
    ASSERT hive.app_context_is_attached( 'app' ), 'app in the live stage must be attached';
    ASSERT EXISTS ( SELECT 1 FROM hafd.contexts_log WHERE context_name = 'app' AND event_type = 'STATE_CHANGED' AND application_stage = 'live' )
         , 'the stage change of app was not logged';

    ASSERT ( SELECT stage FROM A.stages WHERE phase = 'live' AND context = 'child' ) = 'MASSIVE'
         , 'child is held below the head by its parent and must keep its massive stage';
END;
$BODY$
;
