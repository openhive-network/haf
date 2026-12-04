-- While hived's stager holds hive.operation_stage_hold_key() (HAF dumps a massive sync), a consumer of the operation
-- stage is given blocks only up to the last staged chunk boundary below HAF's head, so each of its batches finds its
-- chunk staged, and massive sync pacing measures its lead from there (hive.massive_sync_contexts().available_block).
-- A context that does not consume the stage, a stager that holds nothing and HAF live are not held. A consumer that read
-- past its hold on its own is paced from HAF's head.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA A;
    PERFORM hive.app_create_context( _name => 'consumer', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 5, 10000 ), hafd.live_stage() ] );
    PERFORM hive.app_create_context( _name => 'plain', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 5, 10000 ), hafd.live_stage() ] );
    -- read past the hold, not through hive.app_next_iteration
    PERFORM hive.app_create_context( _name => 'reader', _schema => 'a', _is_forking => FALSE, _stages => ARRAY[ hive.stage( 'MASSIVE', 5, 10000 ), hafd.live_stage() ] );
    -- as their first hive.app_attach_staged_operations makes them
    UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name IN ( 'consumer', 'reader' );
    UPDATE hafd.contexts SET current_block_num = 25000 WHERE name = 'reader';

    CREATE TABLE A.delivered( phase TEXT, context TEXT, first_block INTEGER, last_block INTEGER );
    CREATE TABLE A.available( phase TEXT, context TEXT, available_block INTEGER );
    CREATE TABLE A.holds( phase TEXT, hold INTEGER );

    PERFORM hive.set_sync_state( 'REINDEX' );
    -- simulate a massive dump by hived
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 35000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    PERFORM hive.end_massive_sync( 35000 );

    -- the stager staged the chunks of blocks 1..20000, not yet the one of 20001..30000; only the registry is read
    INSERT INTO hafd.operation_stage_chunks( first_block, last_block, chunk_table, row_count, bytes, filenode )
    VALUES ( 1, 10000, 'hafd.operation_stage_chunk_1', 0, 0, 0 ), ( 10001, 20000, 'hafd.operation_stage_chunk_10001', 0, 0, 0 );

    PERFORM test.install_mock_hive_get_estimated_hive_head_block();
    PERFORM test.set_head_block_num( 1000000 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE public.iterate( _phase TEXT )
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __context TEXT;
    __blocks hive.blocks_range;
    __i INTEGER;
BEGIN
    INSERT INTO A.holds VALUES ( _phase, hive.operation_stage_hold( 0 ) );
    -- at or past the last whole chunk below the head, which may be dropped already
    INSERT INTO A.holds VALUES ( _phase || ' past', hive.operation_stage_hold( 30000 ) );
    INSERT INTO A.available SELECT _phase, c.name, c.available_block FROM hive.massive_sync_contexts() c;
    FOREACH __context IN ARRAY ARRAY[ 'consumer', 'plain' ] LOOP
        FOR __i IN 1 .. 10 LOOP
            CALL hive.app_next_iteration( ARRAY[ __context ], __blocks, _wait => FALSE );
            IF __blocks.first_block IS NOT NULL THEN
                INSERT INTO A.delivered VALUES ( _phase, __context, __blocks.first_block, __blocks.last_block );
            END IF;
        END LOOP;
    END LOOP;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    INSERT INTO A.holds VALUES ( 'not held', hive.operation_stage_hold( 0 ) );
    INSERT INTO A.available SELECT 'not held', c.name, c.available_block FROM hive.massive_sync_contexts() c;

    -- as hived's stager while HAF dumps its massive sync
    PERFORM pg_advisory_lock( hive.operation_stage_hold_key() );
    CALL public.iterate( 'held' );

    INSERT INTO hafd.operation_stage_chunks( first_block, last_block, chunk_table, row_count, bytes, filenode )
    VALUES ( 20001, 30000, 'hafd.operation_stage_chunk_20001', 0, 0, 0 );
    CALL public.iterate( 'staged' );

    PERFORM hive.set_sync_state( 'LIVE' );
    INSERT INTO A.holds VALUES ( 'live', hive.operation_stage_hold( 0 ) );
    PERFORM hive.set_sync_state( 'REINDEX' );
    COMMIT;

    PERFORM pg_advisory_unlock( hive.operation_stage_hold_key() );
    CALL public.iterate( 'released' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __missing INTEGER;
    __duplicated INTEGER;
BEGIN
    ASSERT ( SELECT array_agg( format( '%s:%s', phase, COALESCE( hold::TEXT, '-' ) ) ORDER BY phase ) FROM A.holds )
        = ARRAY[ 'held:20000', 'held past:30000', 'live:-', 'not held:-', 'released:-', 'released past:-', 'staged:30000', 'staged past:30000' ]
        , format( 'The holds are %s', ( SELECT array_agg( format( '%s:%s', phase, hold ) ) FROM A.holds ) );

    ASSERT ( SELECT array_agg( format( '%s:%s:%s', phase, context, available_block ) ORDER BY phase, context ) FROM A.available )
        = ARRAY[ 'held:consumer:20000', 'held:plain:35000', 'held:reader:35000'
               , 'not held:consumer:35000', 'not held:plain:35000', 'not held:reader:35000'
               , 'released:consumer:35000', 'released:plain:35000', 'released:reader:35000'
               , 'staged:consumer:30000', 'staged:plain:35000', 'staged:reader:30000' ]
        , format( 'The blocks available to pacing are %s', ( SELECT array_agg( format( '%s:%s:%s', phase, context, available_block ) ORDER BY phase, context ) FROM A.available ) );

    ASSERT ( SELECT array_agg( format( '%s:%s', phase, m ) ORDER BY phase ) FROM ( SELECT phase, MAX( last_block ) AS m FROM A.delivered WHERE context = 'consumer' GROUP BY phase ) d )
        = ARRAY[ 'held:20000', 'released:35000', 'staged:30000' ]
        , format( 'The consumer reached %s', ( SELECT array_agg( format( '%s:%s:%s', phase, first_block, last_block ) ) FROM A.delivered WHERE context = 'consumer' ) );
    -- held at a staged chunk boundary, its batches of 10000 blocks stay chunks
    ASSERT NOT EXISTS ( SELECT 1 FROM A.delivered WHERE context = 'consumer' AND phase != 'released' AND ( first_block % 10000 != 1 OR last_block % 10000 != 0 ) )
        , 'A held consumer was given a range that is not a whole chunk';
    ASSERT ( SELECT MAX( last_block ) FROM A.delivered WHERE context = 'plain' AND phase = 'held' ) = 35000
        , 'A context that does not consume the stage was held';

    SELECT COUNT(*) INTO __missing
    FROM generate_series( 1, 35000 ) AS b( num )
    WHERE NOT EXISTS ( SELECT 1 FROM A.delivered d WHERE d.context = 'consumer' AND b.num BETWEEN d.first_block AND d.last_block );
    ASSERT __missing = 0, format( '%s block(s) were never delivered to the consumer', __missing );
    SELECT COUNT(*) INTO __duplicated
    FROM generate_series( 1, 35000 ) AS b( num )
    WHERE ( SELECT COUNT(*) FROM A.delivered d WHERE d.context = 'consumer' AND b.num BETWEEN d.first_block AND d.last_block ) > 1;
    ASSERT __duplicated = 0, format( '%s block(s) were delivered to the consumer more than once', __duplicated );
END;
$BODY$
;
