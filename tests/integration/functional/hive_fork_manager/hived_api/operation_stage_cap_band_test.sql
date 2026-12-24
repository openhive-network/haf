-- A consumer of the operation stage that trails about one cap behind the front, at the chunk of the slowest consumer
-- the stage retains, swings by turns between just within the cap, one chunk more and one chunk less. Once ignored, it is
-- retained again only once it needs no more than the cap less two chunks, so it keeps its state instead of being ignored
-- and retained at each step; retained, it moves within two chunks under the cap and stays retained. A consumer that
-- falls far behind is still ignored.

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
    PERFORM hive.app_create_context( _name => 'mid_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'slow_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts
    SET operation_stage_consumer = TRUE
      , loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 )
      , current_block_num = 100000
    WHERE name IN ( 'fast_ctx', 'mid_ctx', 'slow_ctx' );

    CREATE TABLE public.band_observations(
          chunk_bytes BIGINT
        , slow_retained BOOLEAN[]
        , mid_retained BOOLEAN[]
        , fast_retained BOOLEAN[]
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    -- fast_ctx stays at 100000, so the front is block 110000 and a consumer at block b needs ( 100000 - b ) / 10000 + 1
    -- chunks: at 80000 3, at 70000 4, at 60000 5, at 50000 6, at 0 11
    __mid INTEGER[] := ARRAY[ 70000, 70000, 70000, 70000, 70000, 80000, 80000, 80000, 80000, 80000, 80000 ];
    __slow INTEGER[] := ARRAY[ 60000, 50000, 70000, 50000, 70000, 80000, 60000, 80000, 70000, 0, 80000 ];
    __chunk BIGINT;
    __cap BIGINT;
    __ignored TEXT[] := '{}';
    __step INTEGER;
BEGIN
    __chunk := ( SELECT c.needed_bytes FROM hive.operation_stage_consumers( 1000000000000, 10000 ) c WHERE c.name = 'fast_ctx' );
    __cap := 5 * __chunk;
    INSERT INTO public.band_observations VALUES ( __chunk, '{}', '{}', '{}' );

    -- each step decides as hived's stager does: with the consumers it ignored at the previous one
    FOR __step IN 1 .. cardinality( __slow ) LOOP
        UPDATE hafd.contexts SET current_block_num = __mid[ __step ] WHERE name = 'mid_ctx';
        UPDATE hafd.contexts SET current_block_num = __slow[ __step ] WHERE name = 'slow_ctx';
        UPDATE public.band_observations SET
              slow_retained = slow_retained || ( SELECT c.retained FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE c.name = 'slow_ctx' )
            , mid_retained = mid_retained || ( SELECT c.retained FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE c.name = 'mid_ctx' )
            , fast_retained = fast_retained || ( SELECT c.retained FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE c.name = 'fast_ctx' );
        __ignored := ( SELECT COALESCE( array_agg( c.name ORDER BY c.name ), '{}' ) FROM hive.operation_stage_consumers( __cap, 10000, __ignored ) c WHERE NOT c.retained );
    END LOOP;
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
    SELECT * INTO __o FROM public.band_observations;
    ASSERT __o.chunk_bytes > 0, format( 'A chunk is estimated at %s bytes', __o.chunk_bytes );
    -- with a one-chunk margin slow_ctx, at mid_ctx's chunk and one chunk under the cap, would be retained again at steps
    -- 3 and 5
    ASSERT __o.slow_retained[ 1 : 5 ] = ARRAY[ TRUE, FALSE, FALSE, FALSE, FALSE ]
        , format( 'Swinging two chunks between one above and one under the cap, slow_ctx was retained %s', __o.slow_retained[ 1 : 5 ] );
    ASSERT __o.slow_retained[ 6 : 9 ] = ARRAY[ TRUE, TRUE, TRUE, TRUE ]
        , format( 'Back two chunks under the cap and then moving within two chunks under it, slow_ctx was retained %s', __o.slow_retained[ 6 : 9 ] );
    ASSERT __o.slow_retained[ 10 : 11 ] = ARRAY[ FALSE, TRUE ]
        , format( 'Falling far behind and coming back two chunks under the cap, slow_ctx was retained %s', __o.slow_retained[ 10 : 11 ] );
    ASSERT __o.mid_retained = array_fill( TRUE, ARRAY[ 11 ] ), format( 'mid_ctx, within the cap, was retained %s', __o.mid_retained );
    ASSERT __o.fast_retained = array_fill( TRUE, ARRAY[ 11 ] ), format( 'fast_ctx, far inside the cap, was retained %s', __o.fast_retained );
END;
$BODY$
;
