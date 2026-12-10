-- A consumer of the operation stage that massive sync pacing lets trail by its max lead can need more chunks than the
-- stage's byte cap. Pacing holds it only at its declared max lead, read from hive.massive_sync_contexts, whatever the
-- cap: past the cap the stage ignores it and it reads hafd.operations itself, rather than HAF pausing at the few chunks
-- the cap holds. hive.operation_stage_leads gives the staged chunks pacing logs with its lead.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    INSERT INTO hafd.operation_types VALUES ( 0, 'hive::protocol::vote_operation', FALSE );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 130000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value )
    SELECT hafd.operation_id( b, 0 ), 0, 0, 0, jsonb_build_object( 'block', b, 'pad', repeat( 'x', 100 ) )
    FROM generate_series( 1, 1000 ) b;
    -- no chunk is staged, so each one a consumer needs counts as the same estimate
    UPDATE hafd.hive_state SET consistent_block = 130000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'fast_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'slow_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'other_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts
    SET operation_stage_consumer = ( name != 'other_ctx' )
      , loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 )
      , current_block_num = 120000
    WHERE name IN ( 'fast_ctx', 'slow_ctx', 'other_ctx' );
    -- slow_ctx may trail HAF's head by 100,000 blocks, 11 chunks of need at block 30000, more than the cap of 6 below
    PERFORM hive.app_set_massive_sync_pacing( 'slow_ctx', 100000 );

    CREATE TABLE public.lead_observations(
          chunk_bytes BIGINT
        , listed TEXT[]
        , fast_lead BIGINT
        , positions INTEGER[]
        , paced_lead INTEGER[]
        , paced_max_lead INTEGER[]
        , slow_lead BIGINT[]
        , slow_max_lead BIGINT[]
        , retained_when_ignored BOOLEAN[]
        , retained_when_not_ignored BOOLEAN[]
        , retained_caught_up BOOLEAN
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
    __positions INTEGER[] := ARRAY[ 110000, 100000, 90000, 80000, 70000, 60000, 50000, 40000, 30000, 20000, 10000 ];
    __lead RECORD;
    __paced RECORD;
BEGIN
    -- fast_ctx at 120000 needs the one chunk of blocks 120001..130000
    __chunk := ( SELECT c.needed_bytes FROM hive.operation_stage_consumers( 1000000000000, 10000 ) c WHERE c.name = 'fast_ctx' );
    INSERT INTO public.lead_observations( chunk_bytes, positions, paced_lead, paced_max_lead, slow_lead, slow_max_lead, retained_when_ignored, retained_when_not_ignored )
    VALUES ( __chunk, __positions, '{}', '{}', '{}', '{}', '{}', '{}' );

    -- a cap of 6 chunks holds 5 chunks beyond fast_ctx's one
    UPDATE public.lead_observations SET
          listed = ( SELECT array_agg( l.name ORDER BY l.name ) FROM hive.operation_stage_leads( 6 * __chunk, 10000 ) l )
        , fast_lead = ( SELECT l.lead_bytes FROM hive.operation_stage_leads( 6 * __chunk, 10000 ) l WHERE l.name = 'fast_ctx' );

    FOREACH __position IN ARRAY __positions LOOP
        UPDATE hafd.contexts SET current_block_num = __position WHERE name = 'slow_ctx';
        SELECT l.lead_bytes, l.max_lead_bytes INTO __lead FROM hive.operation_stage_leads( 6 * __chunk, 10000 ) l WHERE l.name = 'slow_ctx';
        -- what pacing reads for slow_ctx, its only paced context: the lead is measured against the last block it may be
        -- given, in head and spread mode alike
        SELECT m.available_block - m.current_block_num AS lead, m.max_lead_blocks INTO __paced FROM hive.massive_sync_contexts() m WHERE m.name = 'slow_ctx';
        UPDATE public.lead_observations SET
              paced_lead = paced_lead || __paced.lead
            , paced_max_lead = paced_max_lead || __paced.max_lead_blocks
            , slow_lead = slow_lead || __lead.lead_bytes
            , slow_max_lead = slow_max_lead || __lead.max_lead_bytes
            , retained_when_ignored = retained_when_ignored
                || ( SELECT c.retained FROM hive.operation_stage_consumers( 6 * __chunk, 10000, ARRAY[ 'slow_ctx' ] ) c WHERE c.name = 'slow_ctx' )
            , retained_when_not_ignored = retained_when_not_ignored
                || ( SELECT c.retained FROM hive.operation_stage_consumers( 6 * __chunk, 10000, '{}' ) c WHERE c.name = 'slow_ctx' );
    END LOOP;

    UPDATE hafd.contexts SET current_block_num = 125000 WHERE name = 'slow_ctx';
    UPDATE public.lead_observations SET retained_caught_up = (
        SELECT c.retained FROM hive.operation_stage_consumers( 6 * __chunk, 10000, ARRAY[ 'slow_ctx' ] ) c WHERE c.name = 'slow_ctx'
    );

    -- a cap of 1 chunk holds nothing beyond fast_ctx's chunk
    UPDATE public.lead_observations SET small_cap_max_lead = (
        SELECT l.max_lead_bytes FROM hive.operation_stage_leads( __chunk, 10000 ) l WHERE l.name = 'slow_ctx'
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
    __pauses BOOLEAN[] := '{}';
BEGIN
    SELECT * INTO __o FROM public.lead_observations;
    ASSERT __o.chunk_bytes > 0, format( 'A chunk is estimated at %s bytes', __o.chunk_bytes );
    ASSERT __o.listed = ARRAY[ 'fast_ctx', 'slow_ctx' ], format( 'The leads list the consumers only, got %s', __o.listed );
    ASSERT __o.fast_lead = 0, format( 'fast_ctx, which needs least, leads by %s bytes', __o.fast_lead );

    -- slow_ctx at 110000 .. 10000 needs 2 .. 12 chunks, 1 .. 11 beyond fast_ctx
    ASSERT __o.slow_lead = ( SELECT array_agg( n * __o.chunk_bytes ORDER BY n ) FROM generate_series( 1, 11 ) n )
        , format( 'slow_ctx led by %s bytes, chunks of %s', __o.slow_lead, __o.chunk_bytes );
    ASSERT __o.slow_max_lead = array_fill( 5 * __o.chunk_bytes, ARRAY[ 11 ] )
        , format( 'The cap holds %s bytes for slow_ctx, chunks of %s', __o.slow_max_lead, __o.chunk_bytes );

    -- pacing reads slow_ctx's declared max lead at every position, however far past the cap its chunks are
    ASSERT __o.paced_max_lead = array_fill( 100000, ARRAY[ 11 ] )
        , format( 'Pacing read slow_ctx''s max lead as %s', __o.paced_max_lead );
    ASSERT __o.paced_lead = ( SELECT array_agg( 130000 - p ORDER BY o ) FROM unnest( __o.positions ) WITH ORDINALITY u( p, o ) )
        , format( 'Pacing read slow_ctx''s lead as %s', __o.paced_lead );

    -- a lead of uncounted operations exceeds the max lead by its blocks alone (massive_sync_lead's max_lead::exceeded_by)
    FOR __i IN 1 .. array_length( __o.positions, 1 ) LOOP
        __pauses := __pauses || ( __o.paced_lead[ __i ] > __o.paced_max_lead[ __i ] );
    END LOOP;
    -- so HAF pauses for slow_ctx only past its declared 100,000 blocks, at 20000 and 10000
    ASSERT __pauses = ARRAY[ FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, TRUE, TRUE ]
        , format( 'At blocks %s HAF paused for slow_ctx: %s', __o.positions, __pauses );
    -- and not at 60000 .. 30000, where slow_ctx's chunks are past what the cap holds for it, the bound pacing must not take
    ASSERT ( SELECT bool_and( __o.slow_lead[ i ] > __o.slow_max_lead[ i ] AND NOT __pauses[ i ] ) FROM generate_series( 6, 9 ) i )
        , 'HAF paused for slow_ctx within its declared max lead, where only the cap was exceeded';

    -- from block 60000 slow_ctx needs more than the cap, so the stage ignores it and it reads hafd.operations itself
    ASSERT __o.retained_when_not_ignored = ARRAY[ TRUE, TRUE, TRUE, TRUE, TRUE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE ]
        , format( 'Not ignored before, slow_ctx was retained %s', __o.retained_when_not_ignored );
    -- once ignored, slow_ctx is retained again only at fast_ctx's chunk, not as soon as it fits the cap: until then the
    -- stage keeps the chunks it still needs within the cap (operation_stage_hysteresis_test)
    ASSERT __o.retained_when_ignored = array_fill( FALSE, ARRAY[ 11 ] )
        , format( 'Ignored before, slow_ctx behind fast_ctx''s chunk was retained %s', __o.retained_when_ignored );
    ASSERT __o.retained_caught_up, 'Ignored before, slow_ctx at fast_ctx''s chunk was not retained';

    ASSERT __o.small_cap_max_lead IS NULL, format( 'A cap that holds no lead held %s bytes for slow_ctx', __o.small_cap_max_lead );
END;
$BODY$
;
