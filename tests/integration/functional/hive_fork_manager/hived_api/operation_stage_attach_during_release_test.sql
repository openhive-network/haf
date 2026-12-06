-- An attach of hive.app_attach_staged_operations while a release of the operation stage, in another session, drops the
-- chunk the view of the attacher's previous call reads, and with it that view: the attach waits for the release to
-- commit and then attaches its new range over the view dropped under it. (The release committing between the attach's
-- lookup of its previous view and its lock on it, which CREATE OR REPLACE VIEW did not survive, is too narrow a window
-- to be timed from SQL.)

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;

    INSERT INTO hafd.operation_types VALUES ( 0, 'hive::protocol::vote_operation', FALSE );
    INSERT INTO hafd.blocks
    SELECT b, '\xBADD10', '\xCAFE10', '2016-06-22 19:10:21'::TIMESTAMP + b * INTERVAL '3 seconds', 5, '\x4007', E'[]', '\x2157', 'STM65w', 1000, 1000, 1000000, 1000, 1000, 1000, 2000, 2000
    FROM generate_series( 1, 20000 ) b;
    INSERT INTO hafd.accounts( id, name, block_num ) VALUES ( 5, 'initminer', 1 );
    INSERT INTO hafd.operations( id, trx_in_block, op_type_id, op_pos, body_value )
    SELECT hafd.operation_id( b, 0 ), 0, 0, 0, jsonb_build_object( 'block', b )
    FROM generate_series( 1, 20000 ) b;
    UPDATE hafd.hive_state SET consistent_block = 20000;

    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'attach_ctx', _schema => 'test_app' );
    UPDATE hafd.contexts SET loop.current_stage = hive.stage( 'MASSIVE_PROCESSING', 100, 1000 ) WHERE name = 'attach_ctx';

    CREATE TABLE public.stage_observations(
          first_view TEXT
        , released TEXT[]
        , attach_blocked_by_release BOOLEAN
        , second_view TEXT
        , second_error TEXT
        , second_view_rows BIGINT
        , second_view_blocks INT4RANGE
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __attacher_pid INTEGER;
    __i INTEGER;
BEGIN
    PERFORM test.operation_stage_load_chunk( 'stager', 1 );
    PERFORM test.operation_stage_load_chunk( 'stager', 10001 );
    PERFORM dblink_disconnect( 'stager' );

    PERFORM dblink_connect( 'attacher', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    __attacher_pid := ( SELECT pid FROM dblink( 'attacher', 'SELECT pg_backend_pid()' ) AS t( pid INTEGER ) );
    -- the attacher's view of blocks 1..10000 outlives its transaction, over the chunk of blocks 1..10000
    INSERT INTO public.stage_observations( first_view )
    SELECT v FROM dblink( 'attacher', 'SELECT hive.app_attach_staged_operations( ''attach_ctx'', 1, 10000 )::TEXT' ) AS r( v TEXT );
    UPDATE hafd.contexts SET current_block_num = 10000 WHERE name = 'attach_ctx';
    COMMIT;

    -- the release drops the chunk of blocks 1..10000, which the attacher passed, and the attacher's view over it,
    -- and holds both until it commits
    UPDATE public.stage_observations SET released = (
        SELECT array_agg( format( '%s:%s', r.chunk_table, r.dropped::TEXT ) ORDER BY r.chunk_table )
        FROM hive.operation_stage_release( 1000000000000, 10000, INTERVAL '200 ms' ) r );
    PERFORM dblink_send_query( 'attacher', 'SELECT hive.app_attach_staged_operations( ''attach_ctx'', 10001, 20000 )::TEXT' );
    FOR __i IN 1 .. 600 LOOP
        EXIT WHEN pg_backend_pid() = ANY( pg_blocking_pids( __attacher_pid ) ) OR dblink_is_busy( 'attacher' ) = 0;
        PERFORM pg_sleep( 0.1 );
    END LOOP;
    UPDATE public.stage_observations SET attach_blocked_by_release = pg_backend_pid() = ANY( pg_blocking_pids( __attacher_pid ) );
    COMMIT;

    UPDATE public.stage_observations SET second_view = ( SELECT v FROM dblink_get_result( 'attacher', FALSE ) AS r( v TEXT ) );
    UPDATE public.stage_observations SET second_error = dblink_error_message( 'attacher' );
    PERFORM * FROM dblink_get_result( 'attacher', FALSE ) AS r( v TEXT );
    UPDATE public.stage_observations o SET second_view_rows = r.n, second_view_blocks = r.blocks
    FROM dblink( 'attacher', 'SELECT count(*), int4range( MIN( block_num ), MAX( block_num ), ''[]'' ) FROM pg_temp.staged_operations_attach_ctx' )
        AS r( n BIGINT, blocks INT4RANGE );
    PERFORM dblink_disconnect( 'attacher' );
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
    ASSERT __o.first_view = 'staged_operations_attach_ctx', format( 'The first attach returned %s', __o.first_view );
    ASSERT __o.released = ARRAY[ 'hafd.operation_stage_chunk_1:true' ], format( 'The release reported %s', __o.released );
    ASSERT __o.attach_blocked_by_release, 'The attach did not wait for the release holding its previous view';
    ASSERT __o.second_view = 'staged_operations_attach_ctx'
        , format( 'The attach during the release returned %s, failing with: %s', __o.second_view, __o.second_error );
    ASSERT __o.second_view_rows = 10000 AND __o.second_view_blocks = int4range( 10001, 20000, '[]' )
        , format( 'The attached view holds %s operations of blocks %s', __o.second_view_rows, __o.second_view_blocks );
END;
$BODY$
;
