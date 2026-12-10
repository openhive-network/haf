-- A consumer of the operation stage whose need moves around the byte cap, as massive sync pacing lets it trail by its
-- whole max lead, is ignored once and retained again only once it reaches the chunk of the slowest consumer the stage
-- retains, not by turns: hived's stager passes the consumers it ignores. Meanwhile the stage keeps the chunks the
-- ignored consumer still needs while they fit the cap, dropping the lowest first, so the consumer reads them and no
-- chunk is loaded twice. A consumer far inside the cap is retained throughout.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;

    INSERT INTO hafd.operation_types VALUES ( 0, 'hive::protocol::vote_operation', FALSE );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 80000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    -- the same operation in every block, so every chunk takes the same bytes
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value )
    SELECT hafd.operation_id( b, 0 ), 0, 0, 0, jsonb_build_object( 'pad', repeat( 'x', 100 ) )
    FROM generate_series( 1, 80000 ) b;
    UPDATE hafd.hive_state SET consistent_block = 80000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'fast_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'slow_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts
    SET operation_stage_consumer = TRUE
      , loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 )
      , current_block_num = 50000
    WHERE name IN ( 'fast_ctx', 'slow_ctx' );

    CREATE TABLE public.stage_observations(
          estimated_chunk BIGINT
        , slow_retained BOOLEAN[]
        , fast_retained BOOLEAN[]
        , chunk_bytes BIGINT[]
        , loaded INTEGER[]
        , ignored_when_trailing TEXT[]
        , dropped_when_ignored TEXT[]
        , planned_when_ignored INTEGER
        , uncovered_dropped_range BOOLEAN
        , covered_kept_range BOOLEAN
        , retained_back_within_cap BOOLEAN
        , dropped_back_within_cap TEXT[]
        , planned_back_within_cap INTEGER
        , dropped_when_front_moves TEXT[]
        , planned_when_front_moves INTEGER
        , retained_caught_up BOOLEAN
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
        __decisions := __decisions || ( SELECT c.retained FROM hive.operation_stage_consumers( _cap, 10000, __ignored ) c WHERE c.name = _name );
        __ignored := public.stage_ignored( _cap, __ignored );
    END LOOP;
    RETURN __decisions;
END;
$BODY$
;

-- The consumers hived's stager ignores after a step that started with _ignored.
CREATE OR REPLACE FUNCTION public.stage_ignored( _cap BIGINT, _ignored TEXT[] )
    RETURNS TEXT[]
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT COALESCE( array_agg( c.name ORDER BY c.name ), '{}' ) FROM hive.operation_stage_consumers( _cap, 10000, _ignored ) c WHERE NOT c.retained
$BODY$
;

CREATE OR REPLACE FUNCTION public.stage_release( _cap BIGINT, _ignored TEXT[] )
    RETURNS TEXT[]
    LANGUAGE sql
    VOLATILE
AS
$BODY$
    SELECT COALESCE( array_agg( format( '%s:%s', r.chunk_table, r.dropped::TEXT ) ORDER BY r.chunk_table ), '{}' )
    FROM hive.operation_stage_release( _cap, 10000, INTERVAL '200 ms', FALSE, _ignored ) r
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __estimate BIGINT;
    __chunk BIGINT;
    __cap BIGINT;
    __next INTEGER;
    __loaded INTEGER[] := '{}';
    __ignored TEXT[];
BEGIN
    -- with no chunk staged yet each chunk counts as the same estimate; fast_ctx at 50000 needs the one of 50001..60000
    __estimate := ( SELECT c.needed_bytes FROM hive.operation_stage_consumers( 1000000000000, 10000 ) c WHERE c.name = 'fast_ctx' );
    INSERT INTO public.stage_observations( estimated_chunk ) VALUES ( __estimate );

    -- a cap of 4 chunks: slow_ctx at 10000 needs 5, at 20000 4, at 30000 3, at 40000 2, at 50000 1, as fast_ctx
    UPDATE public.stage_observations SET
          slow_retained = public.stage_decisions( 4 * __estimate, ARRAY[ 20000, 10000, 20000, 30000, 40000, 30000, 20000, 50000 ], 'slow_ctx' )
        , fast_retained = public.stage_decisions( 4 * __estimate, ARRAY[ 20000, 10000, 20000, 30000, 40000, 30000, 20000, 50000 ], 'fast_ctx' );

    -- the stager loads what both need, under a cap that holds it
    UPDATE hafd.contexts SET current_block_num = 20000 WHERE name = 'slow_ctx';
    LOOP
        __next := hive.operation_stage_next_chunk( 1000000000000, 10000 );
        EXIT WHEN __next IS NULL OR cardinality( __loaded ) > 10;
        PERFORM test.operation_stage_load_chunk( 'stager', __next );
        __loaded := __loaded || __next;
    END LOOP;
    UPDATE public.stage_observations SET
          loaded = __loaded
        , chunk_bytes = ( SELECT array_agg( sc.bytes ORDER BY sc.first_block ) FROM hafd.operation_stage_chunks sc );
    __chunk := ( SELECT MAX( sc.bytes ) FROM hafd.operation_stage_chunks sc );
    __cap := 4 * __chunk;
    COMMIT;

    -- fast_ctx moves on: slow_ctx at 20000 needs the 4 staged chunks and the one of 60001..70000, more than the cap
    UPDATE hafd.contexts SET current_block_num = 60000 WHERE name = 'fast_ctx';
    __ignored := public.stage_ignored( __cap, '{}' );
    UPDATE public.stage_observations SET
          ignored_when_trailing = __ignored
        , dropped_when_ignored = public.stage_release( __cap, __ignored );
    __next := hive.operation_stage_next_chunk( __cap, 10000, __ignored );
    UPDATE public.stage_observations SET planned_when_ignored = __next;
    PERFORM test.operation_stage_load_chunk( 'stager', __next );
    COMMIT;

    -- the ignored slow_ctx finds the chunk dropped for room missing, and reads the kept ones
    UPDATE public.stage_observations SET
          uncovered_dropped_range = hive.app_attach_staged_operations( 'slow_ctx', 20001, 30000 ) IS NULL
        , covered_kept_range = hive.app_attach_staged_operations( 'slow_ctx', 30001, 40000 ) IS NOT NULL;
    COMMIT;

    -- slow_ctx passes the dropped chunk: what it needs fits the cap again, all staged, and it is still ignored
    UPDATE hafd.contexts SET current_block_num = 30000 WHERE name = 'slow_ctx';
    UPDATE public.stage_observations SET
          retained_back_within_cap = ( SELECT c.retained FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE c.name = 'slow_ctx' );
    __ignored := public.stage_ignored( __cap, __ignored );
    UPDATE public.stage_observations SET dropped_back_within_cap = public.stage_release( __cap, __ignored );
    UPDATE public.stage_observations SET planned_back_within_cap = hive.operation_stage_next_chunk( __cap, 10000, __ignored );
    COMMIT;

    -- fast_ctx moves on again: the lowest chunk slow_ctx still needs no longer fits
    UPDATE hafd.contexts SET current_block_num = 70000 WHERE name = 'fast_ctx';
    __ignored := public.stage_ignored( __cap, __ignored );
    UPDATE public.stage_observations SET dropped_when_front_moves = public.stage_release( __cap, __ignored );
    UPDATE public.stage_observations SET planned_when_front_moves = hive.operation_stage_next_chunk( __cap, 10000, __ignored );
    COMMIT;

    -- slow_ctx reaches fast_ctx's chunk
    UPDATE hafd.contexts SET current_block_num = 70000 WHERE name = 'slow_ctx';
    UPDATE public.stage_observations SET
          retained_caught_up = ( SELECT c.retained FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE c.name = 'slow_ctx' );
    PERFORM dblink_disconnect( 'stager' );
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
    ASSERT __o.estimated_chunk > 0, format( 'A chunk is estimated at %s bytes', __o.estimated_chunk );
    -- with the old 2-chunk margin slow_ctx would be retained again at 30000 and ignored again at 10000 or 20000
    ASSERT __o.slow_retained = ARRAY[ TRUE, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE, TRUE ]
        , format( 'Moving within its band around the cap, slow_ctx was retained %s', __o.slow_retained );
    ASSERT __o.fast_retained = array_fill( TRUE, ARRAY[ 8 ] )
        , format( 'fast_ctx, far inside the cap, was retained %s', __o.fast_retained );

    ASSERT __o.loaded = ARRAY[ 20001, 30001, 40001, 50001 ], format( 'The stager loaded the chunks %s', __o.loaded );
    ASSERT ( SELECT COUNT( DISTINCT b ) = 1 FROM unnest( __o.chunk_bytes ) b ), format( 'The chunks take %s bytes', __o.chunk_bytes );

    ASSERT __o.ignored_when_trailing = ARRAY[ 'slow_ctx' ], format( 'Past the cap the stager ignores %s', __o.ignored_when_trailing );
    -- the cap holds 3 chunks beyond fast_ctx's: only the lowest of the 4 slow_ctx still needs is dropped
    ASSERT __o.dropped_when_ignored = ARRAY[ 'hafd.operation_stage_chunk_20001:true' ]
        , format( 'Ignoring slow_ctx, release dropped %s', __o.dropped_when_ignored );
    ASSERT __o.planned_when_ignored = 60001, format( 'With slow_ctx ignored, the stager planned chunk %s', __o.planned_when_ignored );
    ASSERT __o.uncovered_dropped_range, 'The ignored slow_ctx was given the range of the dropped chunk';
    ASSERT __o.covered_kept_range, 'The ignored slow_ctx was not given the range of a kept chunk';

    ASSERT NOT __o.retained_back_within_cap, 'slow_ctx, behind fast_ctx''s chunk, was retained again as soon as it fit the cap';
    ASSERT __o.dropped_back_within_cap = '{}', format( 'Back within the cap, release dropped %s', __o.dropped_back_within_cap );
    ASSERT __o.planned_back_within_cap IS NULL, format( 'Back within the cap, the stager planned chunk %s', __o.planned_back_within_cap );

    ASSERT __o.dropped_when_front_moves = ARRAY[ 'hafd.operation_stage_chunk_30001:true' ]
        , format( 'With the front moved, release dropped %s', __o.dropped_when_front_moves );
    ASSERT __o.planned_when_front_moves = 70001, format( 'With the front moved, the stager planned chunk %s', __o.planned_when_front_moves );

    ASSERT __o.retained_caught_up, 'slow_ctx, at fast_ctx''s chunk, was not retained again';
END;
$BODY$
;
