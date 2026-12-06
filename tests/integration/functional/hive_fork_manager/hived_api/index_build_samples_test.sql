-- hive.index_build_samples, as hived's sampler calls it from another session while hive.restore_index builds an
-- index: it sees the build, names the index the session builds (hive.index_build_lock_key) although its 'creating'
-- status is not committed yet, and reports the relation, the phase, the parallel workers and the heap blocks.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    CREATE TABLE public.sampled( id INTEGER );
    INSERT INTO public.sampled SELECT generate_series( 1, 1000 );
    -- slows the build's scan of the table down, so that it can be sampled
    CREATE FUNCTION public.slow_identity( _id INTEGER ) RETURNS INTEGER LANGUAGE plpgsql IMMUTABLE AS
    $f$ BEGIN PERFORM pg_sleep( 0.01 ); RETURN _id; END $f$;
    INSERT INTO hafd.indexes_constraints( table_name, index_constraint_name, command, is_constraint, is_index, is_foreign_key, contexts )
    VALUES ( 'public.sampled', 'sampled_slow', 'CREATE INDEX sampled_slow ON public.sampled ( public.slow_identity( id ) )', FALSE, TRUE, FALSE, '{}' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __i INTEGER;
BEGIN
    CREATE TABLE public.samples AS SELECT * FROM hive.index_build_samples( 'public.sampled' ) LIMIT 0;

    PERFORM dblink_connect( 'builder', format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) ) );
    PERFORM dblink_send_query( 'builder', 'SELECT hive.restore_index( command ) FROM hafd.indexes_constraints WHERE index_constraint_name = ''sampled_slow''' );

    FOR __i IN 1 .. 100 LOOP
        PERFORM pg_stat_clear_snapshot();
        INSERT INTO public.samples
        SELECT * FROM hive.index_build_samples( 'public.sampled' ) s
        WHERE s.phase = 'building index: scanning table';
        EXIT WHEN FOUND;
        PERFORM pg_sleep( 0.1 );
    END LOOP;

    -- raises the builder's error, if it failed
    PERFORM * FROM dblink_get_result( 'builder' ) AS t( restored TEXT );
    PERFORM * FROM dblink_get_result( 'builder' ) AS t( restored TEXT );
    PERFORM dblink_disconnect( 'builder' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __sample RECORD;
BEGIN
    ASSERT ( SELECT count(*) FROM public.samples ) = 1, 'The build was not sampled while it scanned the table';
    SELECT * INTO __sample FROM public.samples;
    ASSERT __sample.index_name = 'sampled_slow', format( 'The sampled build is not named: %s', __sample.index_name );
    ASSERT __sample.relation = 'public.sampled'::regclass::TEXT, format( 'The sampled build is on %s', __sample.relation );
    ASSERT __sample.pid <> pg_backend_pid(), 'The sampled build is not the other session''s';
    ASSERT __sample.workers = 0, format( 'A build of a small table ran with %s parallel workers', __sample.workers );
    ASSERT __sample.io_waits BETWEEN 0 AND 1, format( 'A build without workers had %s sessions waiting for I/O', __sample.io_waits );
    ASSERT __sample.blocks_total = pg_relation_size( 'public.sampled' ) / current_setting( 'block_size' )::BIGINT,
        format( 'The build''s scan covers %s heap blocks, not the table''s', __sample.blocks_total );
    ASSERT __sample.blocks_done BETWEEN 0 AND __sample.blocks_total, format( 'The build scanned %s heap blocks', __sample.blocks_done );

    ASSERT NOT EXISTS( SELECT 1 FROM hive.index_build_samples( 'public.sampled' ) ), 'A build is sampled after it ended';
    ASSERT ( SELECT status FROM hafd.indexes_constraints WHERE index_constraint_name = 'sampled_slow' ) = 'created',
        'The sampled index was not restored';
END;
$BODY$
;
