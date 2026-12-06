-- A context processing blocks early (hive.app_context_set_early_block_processing) while hived restores the
-- indexes of hafd.operations (hive.is_index_phase_heavy): it goes on by default; with hive.index_phase_app_holdback
-- set, it waits while it is more blocks behind HAF's irreversible head than the setting, and goes on once it is
-- not, or once the heavy part of the index phase ends.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __block INTEGER;
BEGIN
    CREATE SCHEMA A;
    PERFORM hive.app_create_context( _name => 'early', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 5, 4 ), hafd.live_stage() ] );
    PERFORM hive.app_context_set_early_block_processing( ARRAY[ 'early' ] );

    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible( 'keep-monotonic' );
    PERFORM hive.set_sync_state( 'REINDEX' );

    FOR __block IN 1 .. 20 LOOP
        INSERT INTO hafd.blocks
        VALUES ( __block, ('\xBADD' || lpad( __block::TEXT, 2, '0' ))::bytea, '\xCAFE20', '2016-06-22 19:10:25-07'::timestamp + __block * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000 );
    END LOOP;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    PERFORM hive.end_massive_sync( 20 );

    PERFORM test.install_mock_hive_get_estimated_hive_head_block();
    PERFORM test.set_head_block_num( 20 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __blocks hive.blocks_range;
    __i INTEGER;
    __raised BOOLEAN := FALSE;
BEGIN
    ASSERT NOT hive.is_index_phase_heavy(), 'The index phase is heavy before a restore runs';
    -- what hived's restore of hafd.operations holds while it runs
    PERFORM pg_advisory_lock( hive.index_restore_lock_key( 'hafd.operations' ) );
    ASSERT hive.is_index_phase_heavy(), 'The index phase is not heavy while hafd.operations is restored';

    ASSERT hive.index_phase_app_holdback() IS NULL, 'The hold-back is on by default';
    ASSERT NOT hive.is_held_back_in_index_phase( ARRAY[ 'early' ] ), 'A context is held back by default';

    PERFORM set_config( 'hive.index_phase_app_holdback', '5', FALSE );
    FOR __i IN 1 .. 3 LOOP
        CALL hive.app_next_iteration( ARRAY[ 'early' ], __blocks, _wait => FALSE );
        ASSERT __blocks IS NULL, 'A context 20 blocks behind got ' || __blocks::TEXT || ' while held back beyond 5';
    END LOOP;
    ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = 'early' ) = 0, 'The held back context processed blocks';

    PERFORM set_config( 'hive.index_phase_app_holdback', '50', FALSE );
    -- the first iterations only attach the context and select its stage
    FOR __i IN 1 .. 5 LOOP
        CALL hive.app_next_iteration( ARRAY[ 'early' ], __blocks, _wait => FALSE );
        EXIT WHEN __blocks IS NOT NULL;
    END LOOP;
    ASSERT __blocks IS NOT NULL, 'A context 20 blocks behind got no blocks while held back only beyond 50';

    PERFORM set_config( 'hive.index_phase_app_holdback', '0', FALSE );
    ASSERT hive.is_held_back_in_index_phase( ARRAY[ 'early' ] ), 'A context behind is not held back with 0';
    PERFORM pg_advisory_unlock( hive.index_restore_lock_key( 'hafd.operations' ) );
    FOR __i IN 1 .. 20 LOOP
        CALL hive.app_next_iteration( ARRAY[ 'early' ], __blocks, _wait => FALSE );
        EXIT WHEN __blocks IS NULL AND ( SELECT current_block_num FROM hafd.contexts WHERE name = 'early' ) >= 20;
    END LOOP;

    PERFORM set_config( 'hive.index_phase_app_holdback', 'x', FALSE );
    BEGIN
        PERFORM hive.index_phase_app_holdback();
    EXCEPTION WHEN raise_exception THEN
        __raised := TRUE;
    END;
    ASSERT __raised, 'A hold-back that is not a number of blocks is accepted';
    PERFORM set_config( 'hive.index_phase_app_holdback', '', FALSE );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT ( SELECT current_block_num FROM hafd.contexts WHERE name = 'early' ) = 20,
        'The context did not reach the dumped head once the heavy part of the index phase ended';
    ASSERT hive.index_phase_app_holdback() IS NULL, 'The hold-back is on with an empty setting';
END;
$BODY$
;
