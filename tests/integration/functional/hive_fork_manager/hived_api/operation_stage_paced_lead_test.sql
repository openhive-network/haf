-- A consumer of the operation stage that massive sync pacing lets trail by its max lead can need more chunks than the
-- stage's byte cap, which would then ignore it. hive.operation_stage_leads gives the lead pacing also holds such a
-- consumer within: wherever its lead fits, the stage retains it, even one it ignores already, and pacing holds it before
-- the stage would ignore it.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    INSERT INTO hafd.operation_types VALUES ( 0, 'hive::protocol::vote_operation', FALSE );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 100000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value )
    SELECT hafd.operation_id( b, 0 ), 0, 0, 0, jsonb_build_object( 'block', b, 'pad', repeat( 'x', 100 ) )
    FROM generate_series( 1, 1000 ) b;
    -- no chunk is staged, so each one a consumer needs counts as the same estimate
    UPDATE hafd.hive_state SET consistent_block = 100000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'fast_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'slow_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'other_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts
    SET operation_stage_consumer = ( name != 'other_ctx' )
      , loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 )
      , current_block_num = 90000
    WHERE name IN ( 'fast_ctx', 'slow_ctx', 'other_ctx' );
    -- slow_ctx may trail fast_ctx by 60,000 blocks, 7 chunks of need at block 30000, more than the cap of 6 below
    PERFORM hive.app_set_massive_sync_pacing( 'slow_ctx', 60000 );

    CREATE TABLE public.lead_observations(
          chunk_bytes BIGINT
        , listed TEXT[]
        , fast_lead BIGINT
        , positions INTEGER[]
        , slow_lead BIGINT[]
        , slow_max_lead BIGINT[]
        , retained_when_ignored BOOLEAN[]
        , retained_when_not_ignored BOOLEAN[]
        , small_cap_max_lead BIGINT
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __chunk BIGINT;
    __position INTEGER;
    __positions INTEGER[] := ARRAY[ 80000, 70000, 60000, 50000, 40000, 30000 ];
    __lead RECORD;
BEGIN
    -- fast_ctx at 90000 needs the one chunk of blocks 90001..100000
    __chunk := ( SELECT c.needed_bytes FROM hive.operation_stage_consumers( 1000000000000, 10000 ) c WHERE c.name = 'fast_ctx' );
    INSERT INTO public.lead_observations( chunk_bytes, positions, slow_lead, slow_max_lead, retained_when_ignored, retained_when_not_ignored )
    VALUES ( __chunk, __positions, '{}', '{}', '{}', '{}' );

    -- a cap of 6 chunks and a margin of 2: the cap holds 3 chunks beyond fast_ctx's one and the margin
    UPDATE public.lead_observations SET
          listed = ( SELECT array_agg( l.name ORDER BY l.name ) FROM hive.operation_stage_leads( 6 * __chunk, 10000, 20000 ) l )
        , fast_lead = ( SELECT l.lead_bytes FROM hive.operation_stage_leads( 6 * __chunk, 10000, 20000 ) l WHERE l.name = 'fast_ctx' );

    FOREACH __position IN ARRAY __positions LOOP
        UPDATE hafd.contexts SET current_block_num = __position WHERE name = 'slow_ctx';
        SELECT l.lead_bytes, l.max_lead_bytes INTO __lead FROM hive.operation_stage_leads( 6 * __chunk, 10000, 20000 ) l WHERE l.name = 'slow_ctx';
        UPDATE public.lead_observations SET
              slow_lead = slow_lead || __lead.lead_bytes
            , slow_max_lead = slow_max_lead || __lead.max_lead_bytes
            , retained_when_ignored = retained_when_ignored
                || ( SELECT c.retained FROM hive.operation_stage_consumers( 6 * __chunk, 10000, ARRAY[ 'slow_ctx' ], 20000 ) c WHERE c.name = 'slow_ctx' )
            , retained_when_not_ignored = retained_when_not_ignored
                || ( SELECT c.retained FROM hive.operation_stage_consumers( 6 * __chunk, 10000, '{}', 20000 ) c WHERE c.name = 'slow_ctx' );
    END LOOP;

    -- a cap of 3 chunks holds nothing beyond fast_ctx's chunk and the margin
    UPDATE public.lead_observations SET small_cap_max_lead = (
        SELECT l.max_lead_bytes FROM hive.operation_stage_leads( 3 * __chunk, 10000, 20000 ) l WHERE l.name = 'slow_ctx'
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __o RECORD;
    __i INTEGER;
BEGIN
    SELECT * INTO __o FROM public.lead_observations;
    ASSERT __o.chunk_bytes > 0, format( 'A chunk is estimated at %s bytes', __o.chunk_bytes );
    ASSERT __o.listed = ARRAY[ 'fast_ctx', 'slow_ctx' ], format( 'The leads list the consumers only, got %s', __o.listed );
    ASSERT __o.fast_lead = 0, format( 'fast_ctx, which needs least, leads by %s bytes', __o.fast_lead );

    -- slow_ctx at 80000 .. 30000 needs 2 .. 7 chunks, 1 .. 6 beyond fast_ctx
    ASSERT __o.slow_lead = ( SELECT array_agg( n * __o.chunk_bytes ORDER BY n ) FROM generate_series( 1, 6 ) n )
        , format( 'slow_ctx led by %s bytes, chunks of %s', __o.slow_lead, __o.chunk_bytes );
    ASSERT __o.slow_max_lead = array_fill( 3 * __o.chunk_bytes, ARRAY[ 6 ] )
        , format( 'slow_ctx was let lead by %s bytes, chunks of %s', __o.slow_max_lead, __o.chunk_bytes );

    -- at its max lead of 60,000 blocks (block 30000) slow_ctx needs more than the cap, so the stage ignores it
    ASSERT __o.retained_when_not_ignored = ARRAY[ TRUE, TRUE, TRUE, TRUE, TRUE, FALSE ]
        , format( 'Not ignored before, slow_ctx was retained %s', __o.retained_when_not_ignored );
    FOR __i IN 1 .. array_length( __o.positions, 1 ) LOOP
        -- wherever pacing lets slow_ctx be, the stage retains it, even after ignoring it
        IF __o.slow_lead[ __i ] <= __o.slow_max_lead[ __i ] THEN
            ASSERT __o.retained_when_ignored[ __i ]
                , format( 'At block %s, within its stage lead, slow_ctx ignored before was not retained', __o.positions[ __i ] );
        END IF;
        -- and it holds slow_ctx before the stage ignores it
        IF NOT __o.retained_when_not_ignored[ __i ] THEN
            ASSERT __o.slow_lead[ __i ] > __o.slow_max_lead[ __i ]
                , format( 'At block %s the stage ignores slow_ctx, which pacing lets lead', __o.positions[ __i ] );
        END IF;
    END LOOP;
    -- pacing holds slow_ctx from block 50000, while the stage still retains it there and at 40000: the margin
    ASSERT __o.slow_lead[ 4 ] > __o.slow_max_lead[ 4 ] AND __o.retained_when_not_ignored[ 4 ] AND __o.retained_when_not_ignored[ 5 ]
        , 'Pacing holds slow_ctx at block 50000, with the margin to spare before the stage ignores it';

    ASSERT __o.small_cap_max_lead IS NULL, format( 'A cap that holds no lead let slow_ctx lead by %s bytes', __o.small_cap_max_lead );
END;
$BODY$
;
