-- The operation stage's chunks, loaded as hived's stager loads them (test.operation_stage_load_chunk): frozen and
-- all-visible from their COPY FREEZE, seen by applications only once the load commits, attached by
-- hive.app_attach_staged_operations over the chunks covering a range, and a fallback (NULL) for a range with a chunk
-- missing, past HAF's consistent block, or truncated behind the registry's back. Each attach is counted, as covered or
-- fallback, for hived's coverage line (hive.operation_stage_take_coverage), which counts each one once.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    CREATE EXTENSION IF NOT EXISTS pg_visibility;
    CREATE EXTENSION IF NOT EXISTS pageinspect;

    INSERT INTO hafd.operation_types
    VALUES
          ( 0, 'hive::protocol::vote_operation', FALSE )
        -- a rare virtual type, which the stage once left out
        , ( 60, 'hive::protocol::hardfork_operation', TRUE )
        , ( 64, 'hive::protocol::producer_reward_operation', TRUE )
        , ( 70, 'hive::protocol::fill_vesting_withdraw_operation', TRUE )
    ;
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 20005 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value, custom_json_type_id )
    SELECT hafd.operation_id( b, t.pos ), t.trx_in_block, t.op_type_id, t.pos
         , jsonb_build_object( 'type', t.op_type_id, 'value', jsonb_build_object( 'block', b, 'pad', repeat( 'x', 100 ) ) )
         , CASE WHEN t.op_type_id = 0 THEN 7 END
    FROM generate_series( 1, 20005 ) b
    CROSS JOIN ( VALUES ( 0, 0, 0 ), ( 1, -1, 64 ), ( 2, -1, 60 ), ( 3, -1, 70 ) ) t( pos, trx_in_block, op_type_id );
    UPDATE hafd.hive_state SET consistent_block = 20005;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'stage_ctx', _schema => 'test_app' );

    CREATE TABLE public.stage_observations(
          planned_without_consumer INTEGER
        , attached_before_load TEXT
        , planned_first INTEGER
        , attached_uncommitted TEXT
        , chunk_visible_uncommitted BOOLEAN
        , loaded_rows BIGINT
        , attached_committed TEXT
        , view_rows BIGINT
        , view_rows_wrong BIGINT
        , rare_type_rows BIGINT
        , chunk_pages BIGINT
        , all_visible_pages BIGINT
        , visible_not_frozen_pages BIGINT
        , not_frozen_tuples BIGINT
        , attached_with_chunk_missing TEXT
        , planned_second INTEGER
        , attached_two_chunks TEXT
        , two_chunks_rows BIGINT
        , planned_past_head INTEGER
        , attached_past_head TEXT
        , attached_truncated TEXT
        , coverage TEXT[]
        , coverage_taken_again BIGINT
        , registry INTEGER[]
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __cap BIGINT := 1000000000000;
    __lookahead INTEGER := 20000;
    __view REGCLASS;
BEGIN
    INSERT INTO public.stage_observations( planned_without_consumer ) VALUES ( hive.operation_stage_next_chunk( __cap, __lookahead ) );
    -- the first attach finds no chunk, and makes the context a consumer
    UPDATE public.stage_observations SET attached_before_load = hive.app_attach_staged_operations( 'stage_ctx', 1, 10000 );
    UPDATE public.stage_observations SET planned_first = hive.operation_stage_next_chunk( __cap, __lookahead );
    COMMIT;

    UPDATE public.stage_observations SET loaded_rows = test.operation_stage_load_chunk( 'stager', 1, FALSE );
    UPDATE public.stage_observations SET
          attached_uncommitted = hive.app_attach_staged_operations( 'stage_ctx', 1, 10000 )
        , chunk_visible_uncommitted = to_regclass( 'hafd.operation_stage_chunk_1' ) IS NOT NULL;
    COMMIT;
    PERFORM dblink_exec( 'stager', 'COMMIT' );

    __view := hive.app_attach_staged_operations( 'stage_ctx', 1, 10000 );
    UPDATE public.stage_observations SET attached_committed = __view;
    EXECUTE format( 'UPDATE public.stage_observations SET view_rows = ( SELECT count(*) FROM %s )', __view );
    -- every operation of blocks 1..10000, with its block's time, and nothing else
    EXECUTE format( $SQL$UPDATE public.stage_observations SET view_rows_wrong = ( SELECT count(*) FROM (
        ( SELECT id, block_num, trx_in_block, op_pos, op_type_id, custom_json_type_id, body_value, created_at FROM %1$s
          EXCEPT ALL
          SELECT o.id, b.num, o.trx_in_block, o.op_pos, o.op_type_id, o.custom_json_type_id, o.body_value, b.created_at
          FROM hafd.operations o JOIN hafd.blocks b ON b.num = hafd.operation_id_to_block_num( o.id )
          WHERE b.num BETWEEN 1 AND 10000 )
        UNION ALL
        ( SELECT o.id, b.num, o.trx_in_block, o.op_pos, o.op_type_id, o.custom_json_type_id, o.body_value, b.created_at
          FROM hafd.operations o JOIN hafd.blocks b ON b.num = hafd.operation_id_to_block_num( o.id )
          WHERE b.num BETWEEN 1 AND 10000
          EXCEPT ALL
          SELECT id, block_num, trx_in_block, op_pos, op_type_id, custom_json_type_id, body_value, created_at FROM %1$s )
    ) d )$SQL$, __view );
    EXECUTE format( 'UPDATE public.stage_observations SET rare_type_rows = ( SELECT count(*) FROM %s WHERE op_type_id = 60 )', __view );
    UPDATE public.stage_observations SET
          chunk_pages = pg_relation_size( 'hafd.operation_stage_chunk_1' ) / current_setting( 'block_size' )::BIGINT
        , all_visible_pages = ( SELECT count(*) FROM pg_visibility_map( 'hafd.operation_stage_chunk_1' ) WHERE all_visible )
        , visible_not_frozen_pages = ( SELECT count(*) FROM pg_visibility_map( 'hafd.operation_stage_chunk_1' ) WHERE all_visible AND NOT all_frozen )
        -- HEAP_XMIN_FROZEN (0x0300): a reader checks no transaction status and sets no hint bit for the row
        , not_frozen_tuples = (
            SELECT count(*)
            FROM generate_series( 0, pg_relation_size( 'hafd.operation_stage_chunk_1' ) / current_setting( 'block_size' )::BIGINT - 1 ) p
            CROSS JOIN LATERAL heap_page_items( get_raw_page( 'hafd.operation_stage_chunk_1', p::INTEGER ) ) i
            WHERE i.lp_flags = 1 AND ( i.t_infomask & 768 ) != 768
          );
    COMMIT;

    -- blocks 5001..15000 need the chunk of blocks 10001..20000 too
    UPDATE public.stage_observations SET
          attached_with_chunk_missing = hive.app_attach_staged_operations( 'stage_ctx', 5001, 15000 )
        , planned_second = hive.operation_stage_next_chunk( __cap, __lookahead );
    COMMIT;
    PERFORM test.operation_stage_load_chunk( 'stager', 10001 );
    __view := hive.app_attach_staged_operations( 'stage_ctx', 5001, 15000 );
    UPDATE public.stage_observations SET attached_two_chunks = __view;
    EXECUTE format( 'UPDATE public.stage_observations SET two_chunks_rows = ( SELECT count(*) FROM %s )', __view );
    -- the chunk of blocks 20001..30000 would end past HAF's consistent block 20005
    UPDATE public.stage_observations SET
          planned_past_head = hive.operation_stage_next_chunk( __cap, __lookahead )
        , attached_past_head = hive.app_attach_staged_operations( 'stage_ctx', 19001, 20005 );
    COMMIT;

    -- as crash recovery empties an UNLOGGED table
    TRUNCATE hafd.operation_stage_chunk_10001;
    UPDATE public.stage_observations SET attached_truncated = hive.app_attach_staged_operations( 'stage_ctx', 5001, 15000 );
    PERFORM dblink_disconnect( 'stager' );
    COMMIT;

    UPDATE public.stage_observations SET coverage = ( SELECT array_agg( format( '%s:%s:%s', c.name, c.covered, c.fallback ) ) FROM hive.operation_stage_take_coverage() c );
    UPDATE public.stage_observations SET coverage_taken_again = ( SELECT count(*) FROM hive.operation_stage_take_coverage() );
    UPDATE public.stage_observations SET registry = ( SELECT array_agg( first_block ORDER BY first_block ) FROM hafd.operation_stage_chunks );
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
    ASSERT __o.attached_before_load IS NULL, 'Operations were attached before any chunk was loaded';
    ASSERT ( SELECT operation_stage_consumer FROM hafd.contexts WHERE name = 'stage_ctx' ), 'An attach did not make the context a consumer';
    ASSERT __o.planned_first = 1, format( 'The first chunk planned is %s, not the one of blocks 1..10000', __o.planned_first );

    ASSERT __o.loaded_rows = 40000, format( 'The chunk was loaded with %s rows, not the 4 operations of each of 10000 blocks', __o.loaded_rows );
    ASSERT __o.attached_uncommitted IS NULL, 'A chunk was attached before its load committed';
    ASSERT NOT __o.chunk_visible_uncommitted, 'A chunk table is visible before its load committed';
    ASSERT __o.attached_committed = 'staged_operations_stage_ctx'
        , format( 'The committed chunk was not attached as the context''s view: %s', __o.attached_committed );
    ASSERT __o.view_rows = 40000, format( 'The view has %s rows', __o.view_rows );
    ASSERT __o.view_rows_wrong = 0, format( '%s rows of the view differ from hafd.operations', __o.view_rows_wrong );
    -- a quarter of the chunk's rows here; rare by construction in the chain
    ASSERT __o.rare_type_rows = 10000, format( 'The chunk holds %s rows of a rare virtual operation type, not one per block', __o.rare_type_rows );

    ASSERT __o.chunk_pages > 1, 'The chunk is too small to check its visibility map';
    ASSERT __o.not_frozen_tuples = 0, format( 'COPY FREEZE left %s rows of the chunk not frozen', __o.not_frozen_tuples );
    -- COPY FREEZE marks all-visible and all-frozen each page it starts empty; a page the next batch of rows continues
    -- holds frozen rows too, but stays unmarked
    ASSERT __o.visible_not_frozen_pages = 0, format( '%s all-visible pages of the chunk are not all-frozen', __o.visible_not_frozen_pages );
    ASSERT __o.all_visible_pages * 10 >= __o.chunk_pages * 9
        , format( 'COPY FREEZE marked only %s of the chunk''s %s pages all-visible', __o.all_visible_pages, __o.chunk_pages );

    ASSERT __o.attached_with_chunk_missing IS NULL, 'A range was attached with one of its chunks missing';
    ASSERT __o.planned_second = 10001, format( 'The second chunk planned is %s, not the one of blocks 10001..20000', __o.planned_second );
    ASSERT __o.attached_two_chunks IS NOT NULL, 'A range covered by two chunks was not attached';
    ASSERT __o.two_chunks_rows = 40000, format( 'The view over two chunks has %s rows, not those of blocks 5001..15000', __o.two_chunks_rows );
    ASSERT __o.planned_past_head IS NULL, format( 'Chunk %s, past HAF''s consistent block, was planned', __o.planned_past_head );
    ASSERT __o.attached_past_head IS NULL, 'A range past the staged chunks was attached';
    ASSERT __o.attached_truncated IS NULL, 'A range was attached over a chunk truncated behind the registry''s back';
    -- covered: the committed chunk and the two chunks; fallback: before the load, uncommitted, a chunk missing, past the
    -- head and truncated
    ASSERT __o.coverage = ARRAY[ 'stage_ctx:2:5' ], format( 'The coverage taken is %s', __o.coverage );
    ASSERT __o.coverage_taken_again = 0, format( 'The coverage of %s contexts was taken twice', __o.coverage_taken_again );

    ASSERT __o.registry = ARRAY[ 1, 10001 ], format( 'The registry lists the chunks %s, not exactly the two loaded ones', __o.registry );
    ASSERT hive.operation_stage_op_types() = ( SELECT array_agg( id ORDER BY id ) FROM hafd.operation_types )
       AND hive.operation_stage_op_types() = ARRAY[ 0, 60, 64, 70 ]::SMALLINT[]
        , format( 'The staged types are %s, not every type', hive.operation_stage_op_types() );
END;
$BODY$
;

-- hived's and alice's steps read the chunks before the extension's update, which the update variant of this test runs
-- between its steps and which drops every chunk itself
CREATE OR REPLACE PROCEDURE test_hived_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT has_function_privilege( 'hive.operation_stage_next_chunk(bigint,integer,text[])', 'EXECUTE' )
       AND has_function_privilege( 'hive.operation_stage_create_chunk(integer)', 'EXECUTE' )
       AND has_function_privilege( 'hive.operation_stage_register_chunk(integer,bigint)', 'EXECUTE' )
       AND has_function_privilege( 'hive.operation_stage_release(bigint,integer,interval,boolean,text[])', 'EXECUTE' )
       AND has_function_privilege( 'hive.operation_stage_take_coverage()', 'EXECUTE' )
       AND has_function_privilege( 'hive.operation_stage_hold_key()', 'EXECUTE' )
        , 'hived may not run its stager';
    -- what the consumers compare their types with
    ASSERT hive.operation_stage_op_types() = ARRAY[ 0, 60, 64, 70 ]::SMALLINT[], 'hived reads other staged types';
    -- what the stager's next step reads
    ASSERT hive.operation_stage_next_chunk( 1000000000000, 20000 ) IS NULL, 'hived plans a chunk that is staged or ends past HAF''s consistent block';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE SCHEMA alice_app;
    PERFORM hive.app_create_context( _name => 'alice_ctx', _schema => 'alice_app' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE bob_test_error()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_attach_staged_operations( 'alice_ctx', 1, 10000 );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE alice_test_when()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __view REGCLASS := hive.app_attach_staged_operations( 'alice_ctx', 101, 10000 );
    __rows BIGINT;
BEGIN
    ASSERT __view IS NOT NULL, 'An application cannot attach a staged range of its context';
    EXECUTE format( 'SELECT count(*) FROM %s', __view ) INTO __rows;
    ASSERT __rows = 39600, format( 'An application reads %s staged rows of blocks 101..10000', __rows );
    ASSERT ( SELECT operation_stage_consumer FROM hafd.contexts WHERE name = 'alice_ctx' ), 'An application''s attach did not make its context a consumer';
    ASSERT NOT has_function_privilege( 'hive.operation_stage_create_chunk(integer)', 'EXECUTE' )
       AND NOT has_function_privilege( 'hive.operation_stage_register_chunk(integer,bigint)', 'EXECUTE' )
       AND NOT has_function_privilege( 'hive.operation_stage_release(bigint,integer,interval,boolean,text[])', 'EXECUTE' )
        , 'An application may load or drop chunks';
    ASSERT NOT has_function_privilege( 'hive.operation_stage_take_coverage()', 'EXECUTE' )
       AND NOT has_table_privilege( 'hafd.operation_stage_attaches', 'DELETE' )
        , 'An application may take the stage''s coverage';
    ASSERT ( SELECT count(*) FROM hafd.operation_stage_attaches WHERE context_name = 'alice_ctx' AND covered ) = 1
        , 'An application''s covered attach was not recorded';
END;
$BODY$
;
