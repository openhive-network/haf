-- A consumer of the operation stage whose need hovers at the byte cap, as massive sync pacing moves it within its band,
-- is retained and ignored once per real crossing, not by turns: hived's stager passes the consumers it ignores, and an
-- ignored one is retained again only once it needs _margin_blocks' worth of chunks less than the cap, or no more than
-- the consumer that needs least. A consumer far inside the cap is retained throughout.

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
    UPDATE hafd.contexts
    SET operation_stage_consumer = TRUE
      , loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 )
      , current_block_num = 60000
    WHERE name IN ( 'fast_ctx', 'slow_ctx' );

    CREATE TABLE public.stage_observations(
          chunk_bytes BIGINT
        , slow_retained BOOLEAN[]
        , fast_retained BOOLEAN[]
        , planned_retained INTEGER
        , planned_ignored INTEGER
        , caught_up_retained BOOLEAN[]
    );
END;
$BODY$
;

-- Moves slow_ctx through _positions and decides at each, as hived's stager does every step: with the consumers it
-- ignored at the previous one. Returns the decisions of _name, in order.
CREATE OR REPLACE FUNCTION public.stage_decisions( _cap BIGINT, _positions INTEGER[], _name TEXT )
    RETURNS BOOLEAN[]
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __ignored TEXT[] := '{}';
    __decisions BOOLEAN[] := '{}';
    __position INTEGER;
BEGIN
    FOREACH __position IN ARRAY _positions LOOP
        UPDATE hafd.contexts SET current_block_num = __position WHERE name = 'slow_ctx';
        __decisions := __decisions || ( SELECT c.retained FROM hive.operation_stage_consumers( _cap, 10000, __ignored, 20000 ) c WHERE c.name = _name );
        __ignored := COALESCE( ( SELECT array_agg( c.name ) FROM hive.operation_stage_consumers( _cap, 10000, __ignored, 20000 ) c WHERE NOT c.retained ), '{}' );
    END LOOP;
    RETURN __decisions;
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __chunk BIGINT;
    -- fast_ctx at 60000 stages up to block 70000: slow_ctx at 10000 needs 6 chunks, at 20000 5, at 30000 4, at 40000 3
    __band INTEGER[] := ARRAY[ 20000, 10000, 20000, 10000, 20000, 30000, 40000, 30000, 20000, 10000 ];
BEGIN
    UPDATE hafd.contexts SET current_block_num = 60000 WHERE name = 'fast_ctx';
    -- fast_ctx needs the one chunk of blocks 60001..70000
    __chunk := ( SELECT c.needed_bytes FROM hive.operation_stage_consumers( 1000000000000, 10000 ) c WHERE c.name = 'fast_ctx' );
    INSERT INTO public.stage_observations( chunk_bytes ) VALUES ( __chunk );

    -- the cap holds 5 chunks, and the 20000-block margin 2 more
    UPDATE public.stage_observations SET
          slow_retained = public.stage_decisions( 5 * __chunk, __band, 'slow_ctx' )
        , fast_retained = public.stage_decisions( 5 * __chunk, __band, 'fast_ctx' );

    UPDATE hafd.contexts SET current_block_num = 20000 WHERE name = 'slow_ctx';
    UPDATE public.stage_observations SET
          planned_retained = hive.operation_stage_next_chunk( 5 * __chunk, 10000 )
        , planned_ignored = hive.operation_stage_next_chunk( 5 * __chunk, 10000, ARRAY[ 'slow_ctx' ], 20000 );

    -- a cap of 2 chunks, under the margin: an ignored consumer is retained once it needs no more than fast_ctx
    UPDATE public.stage_observations SET caught_up_retained = public.stage_decisions( 2 * __chunk, ARRAY[ 50000, 40000, 50000, 60000 ], 'slow_ctx' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __o RECORD;
BEGIN
    SELECT * INTO __o FROM public.stage_observations;
    ASSERT __o.chunk_bytes > 0, format( 'A chunk is estimated at %s bytes', __o.chunk_bytes );
    -- without hysteresis slow_ctx would be retained at every 20000 of the band
    ASSERT __o.slow_retained = ARRAY[ TRUE, FALSE, FALSE, FALSE, FALSE, FALSE, TRUE, TRUE, TRUE, FALSE ]
        , format( 'Moving within its band around the cap, slow_ctx was retained %s', __o.slow_retained );
    ASSERT __o.fast_retained = array_fill( TRUE, ARRAY[ 10 ] )
        , format( 'fast_ctx, far inside the cap, was retained %s', __o.fast_retained );
    ASSERT __o.planned_retained = 20001, format( 'With slow_ctx retained, the stager plans chunk %s', __o.planned_retained );
    ASSERT __o.planned_ignored = 60001, format( 'With slow_ctx ignored, the stager plans chunk %s', __o.planned_ignored );
    ASSERT __o.caught_up_retained = ARRAY[ TRUE, FALSE, FALSE, TRUE ]
        , format( 'Under a cap smaller than the margin, slow_ctx was retained %s', __o.caught_up_retained );
END;
$BODY$
;
