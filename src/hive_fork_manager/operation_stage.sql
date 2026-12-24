-- The shared operation stage: during a massive sync, hived's stager (src/sql_serializer/operation_stage.cpp) copies
-- each 10,000-block range of hafd.operations its consumers are about to read, once, into a chunk: a standalone UNLOGGED
-- table loaded by COPY FREEZE in the transaction that created it, so its rows are frozen and its pages all-visible from
-- the start and no reader ever sets a hint bit or dirties a page. Applications read the chunks through
-- hive.app_attach_staged_operations instead of each scanning and copying the range itself.
--
-- A consumer is a context that called hive.app_attach_staged_operations and is not in its live stage, attached or
-- detached (applications run their massive sync detached). A chunk lives until every consumer has passed it, as long
-- as the chunks a consumer still needs fit the stager's byte cap; a consumer that needs more is ignored: the stager loads
-- nothing for it until it reaches the slowest consumer the stage keeps, and keeps the chunks it still needs only while
-- they fit the cap, dropping the lowest first. Without consumers the stager loads nothing and drops every chunk.
--
-- Chunk k holds blocks k * 10000 + 1 .. ( k + 1 ) * 10000, the ranges of applications that sync in 10,000-block
-- batches from block 1, and only blocks at or below HAF's consistent block.
--
-- A chunk can be loaded only once HAF has dumped all its blocks, so a consumer that keeps up with HAF's head would
-- always reach a chunk before it is staged. While HAF dumps a massive sync the stager holds its consumers back
-- (hive.operation_stage_hold): they are given blocks only up to the last staged chunk boundary below HAF's head.

-- The update script generator creates hafd.operation_stage_chunks and hafd.operation_stage_attaches
-- (operation_stage_schema.sql on fresh installs) before the update and adds them to the extension; registering them for
-- pg_dump has to be done in the extension script.
SELECT pg_catalog.pg_extension_config_dump('hafd.operation_stage_chunks', '');
SELECT pg_catalog.pg_extension_config_dump('hafd.operation_stage_attaches', '');

-- The registry does not record what a chunk holds, so a chunk loaded by another version of HAF, which may have staged
-- other operation types, cannot be vouched for: the extension's update drops every chunk (hived stages them again).
DO
$BODY$
DECLARE
    __chunk_table TEXT;
BEGIN
    FOR __chunk_table IN
        SELECT format( 'hafd.%I', c.relname )
        FROM pg_class c
        WHERE c.relnamespace = 'hafd'::REGNAMESPACE AND c.relkind = 'r' AND c.relname LIKE 'operation\_stage\_chunk\_%'
    LOOP
        EXECUTE format( 'DROP TABLE %s CASCADE', __chunk_table );
    END LOOP;
    DELETE FROM hafd.operation_stage_chunks;
END
$BODY$;

-- The first block of the chunk that holds _block_num.
CREATE OR REPLACE FUNCTION hive.operation_stage_chunk_of( _block_num INTEGER )
    RETURNS INTEGER
    LANGUAGE sql
    IMMUTABLE
AS
$BODY$
    SELECT ( GREATEST( _block_num - 1, 0 ) / 10000 ) * 10000 + 1
$BODY$;

-- The operation types a chunk holds: every type, so a consumer that reads all of them (a count of the operations of
-- each type) can read the stage instead of hafd.operations.
CREATE OR REPLACE FUNCTION hive.operation_stage_op_types()
    RETURNS SMALLINT[]
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT COALESCE( array_agg( ot.id ORDER BY ot.id ), '{}' )
    FROM hafd.operation_types ot
$BODY$;

-- The contexts the stage is kept for: those that called hive.app_attach_staged_operations and are not in their
-- live stage, attached or detached.
CREATE OR REPLACE FUNCTION hive.operation_stage_consumer_contexts()
    RETURNS TABLE( name TEXT, current_block_num INTEGER )
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT ctx.name::TEXT, ctx.current_block_num
    FROM hafd.contexts ctx
    WHERE ctx.operation_stage_consumer
      AND ( (ctx.loop).current_stage IS NULL OR (ctx.loop).current_stage != hafd.live_stage() )
$BODY$;

-- The last block of the stage's front: the end of the chunk holding the block _lookahead_blocks past the fastest
-- consumer's, or of the chunk before it when that one does not end at or below HAF's consistent block.
-- NULL without consumers.
CREATE OR REPLACE FUNCTION hive.operation_stage_front( _lookahead_blocks INTEGER )
    RETURNS INTEGER
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT CASE
        WHEN hive.operation_stage_chunk_of( f.front ) + 9999 <= f.head THEN hive.operation_stage_chunk_of( f.front ) + 9999
        ELSE hive.operation_stage_chunk_of( f.front ) - 1
    END
    FROM (
        SELECT LEAST( hs.head, MAX( c.current_block_num ) + _lookahead_blocks ) AS front, hs.head
        FROM hive.operation_stage_consumer_contexts() c
        CROSS JOIN ( SELECT COALESCE( MAX( consistent_block ), 0 ) AS head FROM hafd.hive_state ) hs
        GROUP BY hs.head
    ) f
$BODY$;

-- The bytes a chunk not staged yet is estimated at: the average staged chunk, or before any is staged hafd.operations'
-- average 10,000 blocks.
CREATE OR REPLACE FUNCTION hive.operation_stage_chunk_estimate()
    RETURNS BIGINT
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT COALESCE(
          ( SELECT AVG( sc.bytes )::BIGINT FROM hafd.operation_stage_chunks sc )
        , ( SELECT pg_table_size( 'hafd.operations' ) * 10000 / GREATEST( COALESCE( MAX( hs.consistent_block ), 0 ), 1 ) FROM hafd.hive_state hs )
    )
$BODY$;

-- The consumers of the stage, the slowest first. needed_bytes is the size of the chunks a consumer still needs, from
-- the one holding its next block to the stage's front (hive.operation_stage_front); a chunk not staged yet counts as
-- hive.operation_stage_chunk_estimate(). A consumer that needs
-- more than _cap_bytes is not retained: the stage ignores it.
-- _ignored names the consumers the caller ignores already. The others are retained while they need no more than
-- _cap_bytes, so what a retained consumer needs always fits the cap. An ignored one is retained again only once it needs
-- no more than _cap_bytes less two chunks (hive.operation_stage_chunk_estimate()) and also needs its next block from the
-- chunk of the slowest of those others the stage retains, or with none of them from the chunk of the fastest consumer:
-- retaining it then lowers the stager's floor by no chunk, so it never loads a chunk again. A need moves by a chunk
-- whenever the consumer or the front passes one, and a consumer that trails about one cap behind the front swings by
-- about one and a half chunks around the cap as it and the fastest consumer advance by turns; with two chunks it keeps
-- its state through such swings instead of being ignored and retained by turns. Staying ignored costs it little: while
-- it trails the slowest retained consumer it reads chunks that consumer keeps. A retained one is still ignored as soon
-- as it needs more than the cap. Until it is retained again
-- hive.operation_stage_release keeps the chunks it still needs while they fit the cap, so it reads them as a retained
-- consumer would.
CREATE OR REPLACE FUNCTION hive.operation_stage_consumers( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _ignored TEXT[] = '{}' )
    RETURNS TABLE( name TEXT, current_block_num INTEGER, needed_bytes BIGINT, retained BOOLEAN )
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __front INTEGER := hive.operation_stage_front( _lookahead_blocks );
    __chunk_bytes BIGINT := hive.operation_stage_chunk_estimate();
BEGIN
    IF __front IS NULL THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT w.name, w.current_block_num, w.needed
        , w.needed <= _cap_bytes AND (
              NOT w.was_ignored
              OR ( w.needed <= _cap_bytes - 2 * __chunk_bytes AND w.first_needed >= COALESCE( w.kept_from, w.fastest_from ) ) )
    FROM (
        SELECT n.*
            , MIN( n.first_needed ) FILTER ( WHERE NOT n.was_ignored AND n.needed <= _cap_bytes ) OVER () AS kept_from
            , MAX( n.first_needed ) OVER () AS fastest_from
        FROM (
            SELECT c.name, c.current_block_num, c.name = ANY( COALESCE( _ignored, '{}' ) ) AS was_ignored
                , hive.operation_stage_chunk_of( c.current_block_num + 1 ) AS first_needed, cn.needed
            FROM hive.operation_stage_consumer_contexts() c
            CROSS JOIN LATERAL (
                SELECT COALESCE( SUM( COALESCE( sc.bytes, __chunk_bytes ) ), 0 )::BIGINT AS needed
                FROM generate_series( hive.operation_stage_chunk_of( c.current_block_num + 1 ), __front, 10000 ) k
                LEFT JOIN hafd.operation_stage_chunks sc ON sc.first_block = k
            ) cn
        ) n
    ) w
    ORDER BY w.current_block_num, w.name;
END;
$BODY$;

-- The staged chunks massive sync pacing logs with the lead of each consumer of the stage; they do not bound its lead.
-- lead_bytes is what the consumer needs (hive.operation_stage_consumers) beyond the consumer that needs least, and
-- max_lead_bytes what _cap_bytes holds beyond that one: no chunk a consumer within max_lead_bytes still needs is dropped
-- for room, even while the stage ignores it (hive.operation_stage_release). max_lead_bytes is NULL when the cap holds
-- nothing beyond the consumer that needs least: no lead fits it.
CREATE OR REPLACE FUNCTION hive.operation_stage_leads( _cap_bytes BIGINT, _lookahead_blocks INTEGER )
    RETURNS TABLE( name TEXT, lead_bytes BIGINT, max_lead_bytes BIGINT )
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT c.name
        , c.needed_bytes - MIN( c.needed_bytes ) OVER ()
        , NULLIF( GREATEST( _cap_bytes - MIN( c.needed_bytes ) OVER (), 0 ), 0 )
    FROM hive.operation_stage_consumers( _cap_bytes, _lookahead_blocks ) c
    ORDER BY c.current_block_num, c.name
$BODY$;

-- The first block of the chunk hived's stager loads next, or NULL when there is none to load: the lowest chunk not
-- staged yet from the one holding the next block of the slowest retained consumer up to the stage's front, while the
-- staged chunks take less than _cap_bytes. _ignored as for hive.operation_stage_consumers.
CREATE OR REPLACE FUNCTION hive.operation_stage_next_chunk( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _ignored TEXT[] = '{}' )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __front INTEGER := hive.operation_stage_front( _lookahead_blocks );
    __floor INTEGER;
BEGIN
    IF __front IS NULL OR ( SELECT COALESCE( SUM( sc.bytes ), 0 ) FROM hafd.operation_stage_chunks sc ) >= _cap_bytes THEN
        RETURN NULL;
    END IF;

    SELECT MIN( c.current_block_num ) INTO __floor
    FROM hive.operation_stage_consumers( _cap_bytes, _lookahead_blocks, _ignored ) c
    WHERE c.retained;
    IF __floor IS NULL THEN
        RETURN NULL;
    END IF;

    RETURN (
        SELECT MIN( k )
        FROM generate_series( hive.operation_stage_chunk_of( __floor + 1 ), __front, 10000 ) k
        WHERE NOT EXISTS ( SELECT 1 FROM hafd.operation_stage_chunks sc WHERE sc.first_block = k )
    );
END;
$BODY$;

-- The session-level advisory lock hived's stager holds while it holds its consumers back (hive.operation_stage_hold).
CREATE OR REPLACE FUNCTION hive.operation_stage_hold_key()
    RETURNS BIGINT
    LANGUAGE sql
    IMMUTABLE
AS
$BODY$
    SELECT hashtextextended( 'hive.operation_stage_hold', 0 )
$BODY$;

-- The last block a consumer of the stage at _current_block_num may be given now, or NULL when the consumers are not
-- held back: hived's stager holds them, with hive.operation_stage_hold_key(), only while HAF dumps a massive sync, so a
-- stage that is off, stopped or idle, or HAF live, holds no one. With B the last block of the last whole chunk at or
-- below HAF's consistent block, it is B once that chunk is staged, or once the consumer is at or past B (the chunk
-- may be dropped already), and B - 10000 until then: a consumer that keeps up with HAF waits at a chunk boundary for
-- the next chunk to be dumped and staged, and is never held more than 19,999 blocks behind the consistent block, even
-- when the stager falls behind.
CREATE OR REPLACE FUNCTION hive.operation_stage_hold( _current_block_num INTEGER )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __last INTEGER;
BEGIN
    IF COALESCE( hive.get_sync_state() = 'LIVE', FALSE ) OR NOT hive.is_advisory_lock_granted( hive.operation_stage_hold_key() ) THEN
        RETURN NULL;
    END IF;

    SELECT COALESCE( MAX( hs.consistent_block ), 0 ) / 10000 * 10000 INTO __last FROM hafd.hive_state hs;
    IF _current_block_num < __last AND NOT EXISTS ( SELECT 1 FROM hafd.operation_stage_chunks sc WHERE sc.last_block = __last ) THEN
        __last := __last - 10000;
    END IF;
    RETURN GREATEST( __last, 0 );
END;
$BODY$;

-- Counts and deletes the attaches recorded by hive.app_attach_staged_operations since the last call, per context:
-- those the stage covered and those that fell back to hafd.operations. Rows of transactions still in progress are
-- counted by a later call.
CREATE OR REPLACE FUNCTION hive.operation_stage_take_coverage()
    RETURNS TABLE( name TEXT, covered BIGINT, fallback BIGINT )
    LANGUAGE sql
    VOLATILE
AS
$BODY$
    WITH taken AS (
        DELETE FROM hafd.operation_stage_attaches RETURNING context_name, covered
    )
    SELECT t.context_name, COUNT(*) FILTER ( WHERE t.covered ), COUNT(*) FILTER ( WHERE NOT t.covered )
    FROM taken t
    GROUP BY t.context_name
    ORDER BY t.context_name
$BODY$;

-- Starts the load of the chunk of blocks _first_block .. _first_block + 9999, which must end at or below HAF's
-- consistent block: creates its UNLOGGED table and returns it with the query that reads its rows, in id order.
-- The caller (hived's stager), in the same transaction, streams COPY ( source_query ) TO STDOUT (FORMAT binary) from
-- another connection into COPY chunk_table FROM STDIN (FORMAT binary, FREEZE), as a top-level statement, then calls
-- hive.operation_stage_register_chunk and commits; until then no other session sees the chunk.
CREATE OR REPLACE FUNCTION hive.operation_stage_create_chunk( _first_block INTEGER )
    RETURNS TABLE( chunk_table TEXT, source_query TEXT )
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __last_block INTEGER := _first_block + 9999;
    __head INTEGER;
BEGIN
    IF _first_block IS NULL OR _first_block < 1 OR hive.operation_stage_chunk_of( _first_block ) != _first_block THEN
        RAISE EXCEPTION 'Block % does not start an operation stage chunk', _first_block;
    END IF;
    SELECT COALESCE( MAX( hs.consistent_block ), 0 ) INTO __head FROM hafd.hive_state hs;
    IF __last_block > __head THEN
        RAISE EXCEPTION 'The operation stage chunk of blocks %..% ends past HAF''s consistent block %', _first_block, __last_block, __head;
    END IF;
    IF EXISTS ( SELECT 1 FROM hafd.operation_stage_chunks sc WHERE sc.first_block = _first_block ) THEN
        RAISE EXCEPTION 'The operation stage chunk of blocks %..% is already staged', _first_block, __last_block;
    END IF;

    chunk_table := format( 'hafd.operation_stage_chunk_%s', _first_block );
    -- a table the registry does not list was left by a load that never committed its registry row
    EXECUTE format( 'DROP TABLE IF EXISTS %s CASCADE', chunk_table );
    -- frozen from its load, a chunk never needs a vacuum
    EXECUTE format(
        $SQL$CREATE UNLOGGED TABLE %s (
              id BIGINT NOT NULL
            , block_num INTEGER NOT NULL
            , trx_in_block SMALLINT NOT NULL
            , op_pos INTEGER NOT NULL
            , op_type_id SMALLINT NOT NULL
            , custom_json_type_id SMALLINT
            , body_value JSONB
            , created_at TIMESTAMP WITHOUT TIME ZONE NOT NULL
        ) WITH ( autovacuum_enabled = false, toast.autovacuum_enabled = false )$SQL$
        , chunk_table
    );
    EXECUTE format( 'GRANT SELECT ON %s TO hive_applications_group', chunk_table );
    EXECUTE format( 'ALTER TABLE %s OWNER TO hived_group', chunk_table );

    source_query := format(
        $SQL$SELECT o.id, b.num, o.trx_in_block, o.op_pos, o.op_type_id, o.custom_json_type_id, o.body_value, b.created_at
        FROM hafd.blocks b
        JOIN hafd.operations o ON hafd.operation_id_to_block_num( o.id ) = b.num
        WHERE b.num BETWEEN %1$s AND %2$s
          AND o.id >= hafd.operation_id( %1$s, 0 ) AND o.id < hafd.operation_id( %3$s, 0 )
        ORDER BY o.id$SQL$
        , _first_block, __last_block, __last_block + 1
    );
    RETURN NEXT;
END;
$BODY$;

-- Registers the chunk starting at _first_block, which the caller's transaction created with
-- hive.operation_stage_create_chunk and loaded with _row_count rows. Applications see it once that transaction commits.
CREATE OR REPLACE FUNCTION hive.operation_stage_register_chunk( _first_block INTEGER, _row_count BIGINT )
    RETURNS VOID
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __chunk_table TEXT := format( 'hafd.operation_stage_chunk_%s', _first_block );
BEGIN
    INSERT INTO hafd.operation_stage_chunks( first_block, last_block, chunk_table, row_count, bytes, filenode )
    VALUES (
          _first_block
        , _first_block + 9999
        , __chunk_table
        , _row_count
        , pg_table_size( __chunk_table::REGCLASS )
        , pg_relation_filenode( __chunk_table::REGCLASS )
    );
END;
$BODY$;

-- Drops the chunks that no retained consumer (hive.operation_stage_consumers) still needs and no ignored one keeps:
-- every chunk when there is no retained consumer or with _all; else those every consumer has passed, and of those every
-- retained one has passed but an ignored one still needs, the lowest ones that do not fit what _cap_bytes holds beyond
-- the slowest retained consumer's need, so that what the retained consumers need can still be loaded within the cap;
-- and chunk tables the registry does not list (left by a load that failed before its commit, or emptied with the
-- registry by a crash). A DROP waits at most _lock_timeout for the locks of the chunk's readers; a chunk it cannot lock
-- is kept for a later call. Returns each chunk it tried to drop, and whether it dropped it. A dropped chunk drops the
-- temporary views of hive.app_attach_staged_operations over it. _ignored as for hive.operation_stage_consumers.
CREATE OR REPLACE FUNCTION hive.operation_stage_release( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _lock_timeout INTERVAL, _all BOOLEAN = FALSE, _ignored TEXT[] = '{}' )
    RETURNS TABLE( chunk_table TEXT, dropped BOOLEAN )
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __floor INTEGER;
    __lowest INTEGER;
    __room BIGINT;
    __lock_timeout TEXT := current_setting( 'lock_timeout' );
    __chunk RECORD;
BEGIN
    IF NOT _all THEN
        SELECT MIN( c.current_block_num ) FILTER ( WHERE c.retained ), MIN( c.current_block_num )
            , _cap_bytes - MAX( c.needed_bytes ) FILTER ( WHERE c.retained )
        INTO __floor, __lowest, __room
        FROM hive.operation_stage_consumers( _cap_bytes, _lookahead_blocks, _ignored ) c;
    END IF;

    PERFORM set_config( 'lock_timeout', GREATEST( EXTRACT( EPOCH FROM _lock_timeout ) * 1000, 1 )::BIGINT::TEXT, TRUE );
    FOR __chunk IN
        SELECT b.chunk_table AS name, b.first_block
        FROM (
            SELECT sc.chunk_table, sc.first_block, sc.last_block
                , SUM( sc.bytes ) OVER ( ORDER BY sc.first_block DESC ) AS bytes_down_from_floor
            FROM hafd.operation_stage_chunks sc
            WHERE __floor IS NULL OR sc.last_block <= __floor
        ) b
        WHERE __floor IS NULL OR b.last_block <= __lowest OR b.bytes_down_from_floor > __room
        UNION ALL
        SELECT format( 'hafd.%I', c.relname ), NULL
        FROM pg_class c
        WHERE c.relnamespace = 'hafd'::REGNAMESPACE AND c.relkind = 'r' AND c.relname LIKE 'operation\_stage\_chunk\_%'
          AND NOT EXISTS ( SELECT 1 FROM hafd.operation_stage_chunks sc WHERE sc.chunk_table = format( 'hafd.%I', c.relname ) )
        ORDER BY 2, 1
    LOOP
        chunk_table := __chunk.name;
        BEGIN
            EXECUTE format( 'DROP TABLE IF EXISTS %s CASCADE', __chunk.name );
            DELETE FROM hafd.operation_stage_chunks sc WHERE sc.first_block = __chunk.first_block;
            dropped := TRUE;
        EXCEPTION WHEN lock_not_available THEN
            dropped := FALSE;
        END;
        RETURN NEXT;
    END LOOP;
    PERFORM set_config( 'lock_timeout', __lock_timeout, TRUE );
END;
$BODY$;

-- Returns a temporary view, pg_temp.staged_operations_<_context>, over the staged operations of blocks
-- _first_block.._last_block, or NULL when a chunk covering them is missing or cannot be vouched for: the caller then
-- stages the range itself, as without the stage. It waits for the stager only while a release of chunks the previous
-- call's view reads holds that view.
-- The view has the columns id, block_num, trx_in_block, op_pos, op_type_id, custom_json_type_id, body_value and
-- created_at (the block's), and the operations of every type (hive.operation_stage_op_types()). Use it in the
-- calling transaction only: the chunks are locked against their drop until it ends, and a chunk dropped after that
-- drops the view. Each call drops the view of the previous call, and the objects that depend on it, first. The call makes _context a consumer of the stage until it is live; only a role that may act as the
-- context's owner can make it. Until the context is live, each call also records whether the stage covered the range
-- (hafd.operation_stage_attaches), which hived logs as the stage's coverage.
CREATE OR REPLACE FUNCTION hive.app_attach_staged_operations( _context hafd.context_name, _first_block INTEGER, _last_block INTEGER )
    RETURNS REGCLASS
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __owner NAME;
    __is_consumer BOOLEAN;
    __is_live BOOLEAN;
    __chunk RECORD;
    __parts TEXT[] := '{}';
    __view TEXT := 'staged_operations_' || _context;
    __result REGCLASS;
BEGIN
    IF _first_block IS NULL OR _last_block IS NULL OR _first_block < 1 OR _first_block > _last_block THEN
        RAISE EXCEPTION 'Cannot attach staged operations of blocks %..%', _first_block, _last_block;
    END IF;

    SELECT hc.owner, hc.operation_stage_consumer, COALESCE( (hc.loop).current_stage = hafd.live_stage(), FALSE )
    INTO __owner, __is_consumer, __is_live
    FROM hafd.contexts hc WHERE hc.name = _context;
    IF __owner IS NULL THEN
        RAISE EXCEPTION 'Context % does not exist', _context;
    END IF;
    IF NOT hive.can_impersonate( current_user, __owner ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot attach staged operations for it', current_user, _context;
    END IF;
    IF NOT __is_consumer THEN
        UPDATE hafd.contexts SET operation_stage_consumer = TRUE WHERE name = _context;
    END IF;

    -- The previous view is dropped, not replaced: a release dropping a chunk it reads drops it concurrently, and
    -- CREATE OR REPLACE VIEW, which checks the view's owner between looking it up and locking it, fails ('cache lookup
    -- failed for relation') when the release commits in between, while DROP ... IF EXISTS takes the view as dropped.
    -- It is dropped before any chunk is locked, so that a release that holds the view never waits for this
    -- transaction's locks while this transaction waits for it.
    IF to_regclass( format( 'pg_temp.%I', __view ) ) IS NOT NULL THEN
        EXECUTE format( 'DROP VIEW IF EXISTS pg_temp.%I CASCADE', __view );
    END IF;

    <<chunks>>
    FOR __chunk IN
        SELECT k AS first_block, sc.chunk_table
        FROM generate_series( hive.operation_stage_chunk_of( _first_block ), _last_block, 10000 ) k
        LEFT JOIN hafd.operation_stage_chunks sc ON sc.first_block = k
        ORDER BY k
    LOOP
        IF __chunk.chunk_table IS NULL THEN
            __parts := NULL;
            EXIT chunks;
        END IF;
        BEGIN
            EXECUTE format( 'LOCK TABLE %s IN ACCESS SHARE MODE NOWAIT', __chunk.chunk_table );
        EXCEPTION WHEN lock_not_available OR undefined_table THEN
            __parts := NULL;
            EXIT chunks;
        END;
        -- Locked, the chunk can no longer be dropped. Its registry row, read again, vouches for it unless the table
        -- was truncated (a new filenode) or emptied by crash recovery.
        IF NOT EXISTS (
            SELECT 1 FROM hafd.operation_stage_chunks sc
            WHERE sc.first_block = __chunk.first_block
              AND sc.filenode = pg_relation_filenode( to_regclass( sc.chunk_table ) )
              AND ( sc.row_count = 0 OR pg_relation_size( to_regclass( sc.chunk_table ) ) > 0 )
        ) THEN
            __parts := NULL;
            EXIT chunks;
        END IF;
        __parts := __parts || format(
              'SELECT id, block_num, trx_in_block, op_pos, op_type_id, custom_json_type_id, body_value, created_at FROM %s WHERE block_num BETWEEN %s AND %s'
            , __chunk.chunk_table, _first_block, _last_block
        );
    END LOOP;

    IF __parts IS NOT NULL THEN
        EXECUTE format( 'CREATE TEMPORARY VIEW %I AS %s', __view, array_to_string( __parts, ' UNION ALL ' ) );
        __result := format( 'pg_temp.%I', __view )::REGCLASS;
    END IF;
    IF NOT __is_live THEN
        INSERT INTO hafd.operation_stage_attaches( context_name, covered ) VALUES ( _context, __result IS NOT NULL );
    END IF;
    RETURN __result;
END;
$BODY$;
