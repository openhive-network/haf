-- Which chunks of the operation stage hived's stager loads and drops: a chunk lives until every consumer, attached or
-- detached, has passed it, unless keeping it for a consumer exceeds the byte cap; a chunk a reader holds is kept,
-- without waiting, until it is released; and once no consumer is left out of its live stage every chunk is dropped.
-- Without consumers nothing is planned or dropped.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;

    INSERT INTO hafd.operation_types VALUES ( 0, 'hive::protocol::vote_operation', FALSE );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 50000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value )
    SELECT hafd.operation_id( b, 0 ), 0, 0, 0, jsonb_build_object( 'block', 100000 + b, 'pad', repeat( 'x', 100 ) )
    FROM generate_series( 1, 50000 ) b;
    UPDATE hafd.hive_state SET consistent_block = 50000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'fast_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'slow_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'live_ctx', _schema => 'test_app' );
    PERFORM hive.app_create_context( _name => 'bystander_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts SET current_block_num = 25000, loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 ) WHERE name = 'fast_ctx';
    UPDATE hafd.contexts SET current_block_num = 1000 WHERE name = 'live_ctx';
    -- an application runs its massive sync detached, as hive.app_next_iteration leaves a context in a massive stage
    PERFORM hive.app_context_detach( 'slow_ctx' );
    PERFORM hive.app_set_current_block_num( 'slow_ctx', 5000 );
    UPDATE hafd.contexts SET loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 ) WHERE name = 'slow_ctx';

    CREATE TABLE public.stage_observations(
          planned_without_consumer INTEGER
        , released_without_consumer BIGINT
        , consumers TEXT[]
        , loaded INTEGER[]
        , dropped_for_detached TEXT[]
        , chunks_kept_for_detached INTEGER[]
        , dropped_after_detached_passed TEXT[]
        , chunks_after_detached_passed INTEGER[]
        , cap BIGINT
        , consumers_under_cap TEXT[]
        , dropped_under_cap TEXT[]
        , chunks_under_cap INTEGER[]
        , planned_at_cap INTEGER
        , consumers_caught_up TEXT[]
        , reader_view TEXT
        , release_with_reader TEXT[]
        , release_with_reader_seconds DOUBLE PRECISION
        , chunks_with_reader INTEGER[]
        , release_after_reader TEXT[]
        , reader_view_dropped BOOLEAN
    );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION public.stage_consumers( _cap BIGINT )
    RETURNS TEXT[]
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT array_agg( format( '%s:%s:%s', c.name, c.current_block_num, c.retained::TEXT ) ORDER BY c.current_block_num, c.name )
    FROM hive.operation_stage_consumers( _cap, 10000 ) c
$BODY$
;

CREATE OR REPLACE FUNCTION public.stage_chunks()
    RETURNS INTEGER[]
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT array_agg( first_block ORDER BY first_block ) FROM hafd.operation_stage_chunks
$BODY$
;

CREATE OR REPLACE FUNCTION public.stage_release( _cap BIGINT )
    RETURNS TEXT[]
    LANGUAGE sql
    VOLATILE
AS
$BODY$
    SELECT COALESCE( array_agg( format( '%s:%s', r.chunk_table, r.dropped::TEXT ) ORDER BY r.chunk_table ), '{}' )
    FROM hive.operation_stage_release( _cap, 10000, INTERVAL '200 ms' ) r
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __no_cap BIGINT := 1000000000000;
    __next INTEGER;
    __loaded INTEGER[] := '{}';
    __start TIMESTAMPTZ;
BEGIN
    INSERT INTO public.stage_observations( planned_without_consumer, released_without_consumer )
    VALUES ( hive.operation_stage_next_chunk( __no_cap, 10000 ), ( SELECT count(*) FROM hive.operation_stage_release( __no_cap, 10000, INTERVAL '200 ms' ) ) );

    PERFORM hive.app_attach_staged_operations( 'fast_ctx', 25001, 26000 );
    PERFORM hive.app_attach_staged_operations( 'slow_ctx', 5001, 6000 );
    PERFORM hive.app_attach_staged_operations( 'live_ctx', 1001, 2000 );
    UPDATE hafd.contexts SET loop.current_stage = hafd.live_stage() WHERE name = 'live_ctx';
    UPDATE public.stage_observations SET consumers = public.stage_consumers( __no_cap );
    COMMIT;

    LOOP
        __next := hive.operation_stage_next_chunk( __no_cap, 10000 );
        EXIT WHEN __next IS NULL OR cardinality( __loaded ) > 10;
        PERFORM test.operation_stage_load_chunk( 'stager', __next );
        __loaded := __loaded || __next;
    END LOOP;
    PERFORM dblink_disconnect( 'stager' );
    UPDATE public.stage_observations SET loaded = __loaded;

    -- the detached slow_ctx, at block 5000, has not passed the first chunk
    UPDATE public.stage_observations SET dropped_for_detached = public.stage_release( __no_cap );
    UPDATE public.stage_observations SET chunks_kept_for_detached = public.stage_chunks();
    COMMIT;
    PERFORM hive.app_set_current_block_num( 'slow_ctx', 12000 );
    UPDATE public.stage_observations SET dropped_after_detached_passed = public.stage_release( __no_cap );
    UPDATE public.stage_observations SET chunks_after_detached_passed = public.stage_chunks();
    COMMIT;

    -- a cap that holds the chunks fast_ctx needs, but not the extra one slow_ctx needs
    UPDATE public.stage_observations SET cap = ( SELECT sum( bytes ) FROM hafd.operation_stage_chunks WHERE first_block IN ( 20001, 30001 ) );
    UPDATE public.stage_observations SET consumers_under_cap = public.stage_consumers( cap );
    UPDATE public.stage_observations SET dropped_under_cap = public.stage_release( cap );
    UPDATE public.stage_observations SET chunks_under_cap = public.stage_chunks(), planned_at_cap = hive.operation_stage_next_chunk( cap, 10000 );
    COMMIT;
    PERFORM hive.app_set_current_block_num( 'slow_ctx', 22000 );
    UPDATE public.stage_observations SET consumers_caught_up = public.stage_consumers( cap );
    COMMIT;

    -- a reader in another session holds the chunk of blocks 20001..30000 while both consumers pass it
    PERFORM dblink_connect( 'reader', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    PERFORM dblink_exec( 'reader', 'BEGIN' );
    UPDATE public.stage_observations SET reader_view = (
        SELECT v FROM dblink( 'reader', 'SELECT hive.app_attach_staged_operations( ''fast_ctx'', 25001, 26000 )::TEXT' ) AS r( v TEXT ) );
    UPDATE hafd.contexts SET current_block_num = 31000 WHERE name IN ( 'fast_ctx', 'slow_ctx' );
    COMMIT;
    __start := clock_timestamp();
    UPDATE public.stage_observations SET release_with_reader = public.stage_release( __no_cap );
    UPDATE public.stage_observations SET
          release_with_reader_seconds = EXTRACT( EPOCH FROM clock_timestamp() - __start )
        , chunks_with_reader = public.stage_chunks();
    COMMIT;
    PERFORM dblink_exec( 'reader', 'COMMIT' );
    UPDATE public.stage_observations SET release_after_reader = public.stage_release( __no_cap );
    COMMIT;
    UPDATE public.stage_observations SET reader_view_dropped = (
        SELECT d FROM dblink( 'reader', 'SELECT to_regclass( ''pg_temp.staged_operations_fast_ctx'' ) IS NULL' ) AS r( d BOOLEAN ) );
    PERFORM dblink_disconnect( 'reader' );

    -- the consumers go live; hived releases what is left (test_hived_test_when)
    UPDATE hafd.contexts SET loop.current_stage = hafd.live_stage() WHERE name IN ( 'fast_ctx', 'slow_ctx' );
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
    ASSERT __o.planned_without_consumer IS NULL, 'A chunk is planned without a consumer';
    ASSERT __o.released_without_consumer = 0, 'Something was released without a consumer and a chunk';
    ASSERT __o.consumers = ARRAY[ 'slow_ctx:5000:true', 'fast_ctx:25000:true' ]
        , format( 'The consumers are not exactly the attached and the detached massive-syncing contexts that attached: %s', __o.consumers );
    -- from the chunk slow_ctx reads next to the one 10000 blocks past fast_ctx
    ASSERT __o.loaded = ARRAY[ 1, 10001, 20001, 30001 ], format( 'The stager loaded the chunks %s', __o.loaded );

    ASSERT __o.dropped_for_detached = '{}', format( 'A chunk the detached consumer has not passed was dropped: %s', __o.dropped_for_detached );
    ASSERT __o.chunks_kept_for_detached = ARRAY[ 1, 10001, 20001, 30001 ], format( 'The chunks %s were kept', __o.chunks_kept_for_detached );
    ASSERT __o.dropped_after_detached_passed = ARRAY[ 'hafd.operation_stage_chunk_1:true' ]
        , format( 'Once the detached consumer passed the first chunk, release dropped %s', __o.dropped_after_detached_passed );
    ASSERT __o.chunks_after_detached_passed = ARRAY[ 10001, 20001, 30001 ], format( 'The chunks %s were kept', __o.chunks_after_detached_passed );

    ASSERT __o.consumers_under_cap = ARRAY[ 'slow_ctx:12000:false', 'fast_ctx:25000:true' ]
        , format( 'Under the cap, the consumer that needs more is not the one ignored: %s', __o.consumers_under_cap );
    ASSERT __o.dropped_under_cap = ARRAY[ 'hafd.operation_stage_chunk_10001:true' ]
        , format( 'Under the cap, release dropped %s, not the chunk only the ignored consumer needs', __o.dropped_under_cap );
    ASSERT __o.chunks_under_cap = ARRAY[ 20001, 30001 ], format( 'Under the cap the chunks %s were kept', __o.chunks_under_cap );
    ASSERT __o.planned_at_cap IS NULL, format( 'Chunk %s was planned with the stage at its cap', __o.planned_at_cap );
    ASSERT __o.consumers_caught_up = ARRAY[ 'slow_ctx:22000:true', 'fast_ctx:25000:true' ]
        , format( 'A consumer back within the cap is not retained again: %s', __o.consumers_caught_up );

    ASSERT __o.reader_view = 'staged_operations_fast_ctx', format( 'The reader attached %s', __o.reader_view );
    ASSERT __o.release_with_reader = ARRAY[ 'hafd.operation_stage_chunk_20001:false' ]
        , format( 'With a reader holding the passed chunk, release reported %s', __o.release_with_reader );
    ASSERT __o.release_with_reader_seconds < 5, format( 'Release waited %s s for the reader', __o.release_with_reader_seconds );
    ASSERT __o.chunks_with_reader = ARRAY[ 20001, 30001 ], format( 'With a reader the chunks %s were kept', __o.chunks_with_reader );
    ASSERT __o.release_after_reader = ARRAY[ 'hafd.operation_stage_chunk_20001:true' ]
        , format( 'Once the reader committed, release reported %s', __o.release_after_reader );
    ASSERT __o.reader_view_dropped, 'The reader''s view of the dropped chunk is left';

    ASSERT ( SELECT count(*) FROM hive.operation_stage_consumers( 1000000000000, 10000 ) ) = 0, 'A live context is still a consumer';
END;
$BODY$
;

-- before the extension's update, which the update variant of this test runs between its steps and which drops every
-- chunk itself
CREATE OR REPLACE PROCEDURE test_hived_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __released TEXT[];
BEGIN
    __released := public.stage_release( 1000000000000 );
    ASSERT __released = ARRAY[ 'hafd.operation_stage_chunk_30001:true' ]
        , format( 'With every consumer live, hived''s release reported %s', __released );
    ASSERT NOT EXISTS ( SELECT 1 FROM hafd.operation_stage_chunks ), 'The registry still lists chunks';
    ASSERT NOT EXISTS ( SELECT 1 FROM pg_class WHERE relnamespace = 'hafd'::REGNAMESPACE AND relname LIKE 'operation\_stage\_chunk\_%' )
        , 'A chunk table is left';
    ASSERT hive.operation_stage_next_chunk( 1000000000000, 10000 ) IS NULL, 'A chunk is planned with every consumer live';
END;
$BODY$
;
