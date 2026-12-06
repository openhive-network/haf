--- Returns true if HAF database is immediately ready for app data processing.
CREATE OR REPLACE FUNCTION hive.is_instance_ready()
RETURNS BOOLEAN
AS
$BODY$
BEGIN
  IF NOT EXISTS( SELECT 1 FROM hafd.events_queue ) THEN
      -- hived has not be started yet and db is not fully initialized
      RETURN FALSE;
  END IF;

  IF hive.is_pruning_enabled() THEN
      RETURN TRUE;
  END IF;
  -- Instance is ready when all indexes with a dependency on context 0 have been created
  RETURN NOT EXISTS(
    SELECT 1
    FROM hafd.indexes_constraints 
    WHERE contexts @> ARRAY[0] AND status != 'created'
  );
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Returns true if apps may process irreversible blocks. Like hive.is_instance_ready(), but during a
--- massive sync of hived run with psql-massive-index-policy=keep-monotonic it already holds while hived
--- replays: once every core index the policy keeps (hafd.indexes_constraints.massive_sync_class = 'keep')
--- exists. The deferred core indexes may still be missing; wait for the ones a processing step needs
--- with hive.wait_for_core_indexes.
CREATE OR REPLACE FUNCTION hive.is_instance_ready_for_block_processing()
RETURNS BOOLEAN
AS
$BODY$
BEGIN
  IF NOT EXISTS( SELECT 1 FROM hafd.events_queue ) THEN
      RETURN FALSE;
  END IF;

  IF hive.is_pruning_enabled() THEN
      RETURN TRUE;
  END IF;

  RETURN NOT EXISTS(
    SELECT 1
    FROM hafd.indexes_constraints
    WHERE contexts @> ARRAY[0] AND massive_sync_class = 'keep' AND status != 'created'
  );
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Returns true while hived restores the indexes of hafd.operations or hafd.account_operations after a massive
--- sync (hive.index_restore_lock_key): the heavy part of the index phase, whose builds are bound by reads of the
--- disks that the applications read and write too. An application may poll it to put off its own heavy work,
--- e.g. its index builds and vacuums.
CREATE OR REPLACE FUNCTION hive.is_index_phase_heavy()
RETURNS BOOLEAN
AS
$BODY$
BEGIN
  RETURN hive.is_advisory_lock_granted( hive.index_restore_lock_key( 'hafd.operations' ) )
      OR hive.is_advisory_lock_granted( hive.index_restore_lock_key( 'hafd.account_operations' ) );
END
$BODY$
LANGUAGE plpgsql STABLE;

--- The lead, in blocks behind HAF's irreversible head, beyond which a group of contexts processing blocks early
--- (hive.app_context_set_early_block_processing) waits while hive.is_index_phase_heavy(): the custom setting
--- hive.index_phase_app_holdback, 0 holding back every such group; NULL, holding back none, when it is unset,
--- the default. The applications' sessions read it, so it is set for the database or role.
CREATE OR REPLACE FUNCTION hive.index_phase_app_holdback()
RETURNS INTEGER
AS
$BODY$
DECLARE
  __setting TEXT := NULLIF( current_setting( 'hive.index_phase_app_holdback', TRUE ), '' );
BEGIN
  IF __setting IS NULL THEN
    RETURN NULL;
  END IF;
  IF __setting !~ '^[0-9]{1,9}$' THEN
    RAISE EXCEPTION 'hive.index_phase_app_holdback must be a number of blocks, not ''%''', __setting;
  END IF;
  RETURN __setting::INTEGER;
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Whether the group of contexts waits for the heavy part of the index phase to end: its oldest context is more
--- than hive.index_phase_app_holdback() blocks behind HAF's irreversible head while hive.is_index_phase_heavy().
CREATE OR REPLACE FUNCTION hive.is_held_back_in_index_phase( _context_names hive.contexts_group )
RETURNS BOOLEAN
AS
$BODY$
DECLARE
  __holdback INTEGER := hive.index_phase_app_holdback();
BEGIN
  IF __holdback IS NULL THEN
    RETURN FALSE;
  END IF;
  RETURN COALESCE( ( SELECT consistent_block FROM hafd.hive_state )
                   - ( SELECT min( current_block_num ) FROM hafd.contexts WHERE name = ANY( _context_names ) ) > __holdback, FALSE )
     AND hive.is_index_phase_heavy();
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Readiness hive.app_next_iteration and hive.app_next_block wait for: hive.is_instance_ready(), or
--- hive.is_instance_ready_for_block_processing() when every context of the group opted in with
--- hive.app_context_set_early_block_processing, unless hive.is_held_back_in_index_phase.
CREATE OR REPLACE FUNCTION hive.is_instance_ready_for_contexts( _context_names hive.contexts_group )
RETURNS BOOLEAN
AS
$BODY$
BEGIN
  IF hive.is_instance_ready() THEN
      RETURN TRUE;
  END IF;

  RETURN COALESCE( ( SELECT bool_and( early_block_processing ) FROM hafd.contexts WHERE name = ANY( _context_names ) ), FALSE )
     AND hive.is_instance_ready_for_block_processing()
     AND NOT hive.is_held_back_in_index_phase( _context_names );
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Returns true when the core index _index_name of the hafd table _table_name exists, or, with
--- _index_name NULL, every core index and PK/UNIQUE constraint of the table. During a massive sync
--- with psql-massive-index-policy=keep-monotonic the deferred ones are created only when it ends.
--- Raises when the table or the index is unknown.
CREATE OR REPLACE FUNCTION hive.are_core_indexes_created( _table_name TEXT, _index_name TEXT DEFAULT NULL )
RETURNS BOOLEAN
AS
$BODY$
DECLARE
  __table_name TEXT;
BEGIN
  SELECT n.nspname || '.' || c.relname INTO __table_name
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.oid = to_regclass( _table_name );

  IF __table_name IS NULL THEN
    RAISE EXCEPTION 'Unknown table %', _table_name;
  END IF;

  IF _index_name IS NOT NULL
    AND NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = __table_name AND index_constraint_name = _index_name AND contexts @> ARRAY[0] )
    AND NOT EXISTS( SELECT 1 FROM pg_indexes WHERE schemaname || '.' || tablename = __table_name AND indexname = _index_name )
  THEN
    RAISE EXCEPTION 'Unknown index % of table %', _index_name, __table_name;
  END IF;

  RETURN NOT EXISTS(
    SELECT 1
    FROM hafd.indexes_constraints
    WHERE table_name = __table_name AND contexts @> ARRAY[0] AND NOT is_foreign_key AND status != 'created'
      AND ( _index_name IS NULL OR index_constraint_name = _index_name )
  );
END
$BODY$
LANGUAGE plpgsql STABLE;

--- Waits (until _timeout) until the boolean SQL expression _is_ready holds; the expression may refer
--- to _context_names as $1. _what names the awaited object in the log. Raises exception on _timeout.
--- Logging is gated on whether a real wait occurred: the steady-state hot path
--- (condition already met on first check) is silent. During an actual wait we
--- emit one "Waiting..." line on entry, a heartbeat every ~10 s, and one
--- "ready, exiting" line on the transition out (issue #331).
CREATE OR REPLACE FUNCTION hive.wait_for_instance_condition(IN _context_names hive.contexts_group, IN _is_ready TEXT, IN _what TEXT, IN _timeout INTERVAL, IN _wait_time INTERVAL)
RETURNS VOID
AS
$BODY$
DECLARE
  __waited BOOLEAN := FALSE;
  __last_heartbeat_at TIMESTAMPTZ := CLOCK_TIMESTAMP();
  __ready BOOLEAN;
BEGIN
  WHILE (CLOCK_TIMESTAMP() - TRANSACTION_TIMESTAMP() <= _timeout) LOOP
    EXECUTE 'SELECT ' || _is_ready INTO __ready USING _context_names;
    IF __ready THEN
      IF __waited THEN
        RAISE NOTICE '% is ready. Exiting wait loop.', _what;
      END IF;
      RETURN;
    END IF;

    IF NOT __waited THEN
      RAISE NOTICE 'Waiting for % to be ready...', _what;
      __waited := TRUE;
      __last_heartbeat_at := CLOCK_TIMESTAMP();
    ELSIF CLOCK_TIMESTAMP() - __last_heartbeat_at >= INTERVAL '10 seconds' THEN
      RAISE NOTICE 'Still waiting for % (% s elapsed)', _what,
        extract(epoch from (CLOCK_TIMESTAMP() - TRANSACTION_TIMESTAMP()))::int;
      __last_heartbeat_at := CLOCK_TIMESTAMP();
    END IF;

    --- Update last activity time to prevent auto-detaching of apps stopped by this call, when HAF enters live mode
    UPDATE hafd.contexts
    SET last_active_at = NOW()
    WHERE name = ANY(_context_names);

    PERFORM pg_sleep_for(_wait_time);
  END LOOP;

  RAISE EXCEPTION 'Timeout: % did not get ready in % s', _what, extract(epoch from (_timeout));
END
$BODY$
LANGUAGE plpgsql VOLATILE;

--- Allows to wait (until specified _timeout) until HAF database will be ready for application data processing.
--- Raises exception on _timeout.
CREATE OR REPLACE FUNCTION hive.wait_for_ready_instance(IN _context_names hive.contexts_group, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
RETURNS VOID
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_instance_condition(_context_names, 'hive.is_instance_ready()', 'HAF instance', _timeout, _wait_time);
END
$BODY$
LANGUAGE plpgsql VOLATILE;

--- Allows to wait (until specified _timeout) until hive.is_instance_ready_for_block_processing() holds.
--- Raises exception on _timeout.
CREATE OR REPLACE FUNCTION hive.wait_for_ready_instance_for_block_processing(IN _context_names hive.contexts_group, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
RETURNS VOID
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_instance_condition(_context_names, 'hive.is_instance_ready_for_block_processing()', 'HAF instance for block processing', _timeout, _wait_time);
END
$BODY$
LANGUAGE plpgsql VOLATILE;

--- Waits (until _timeout) for the readiness hive.app_next_iteration and hive.app_next_block require,
--- see hive.is_instance_ready_for_contexts. Raises exception on _timeout.
CREATE OR REPLACE FUNCTION hive.wait_for_ready_instance_for_contexts(IN _context_names hive.contexts_group, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
RETURNS VOID
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_instance_condition(_context_names, 'hive.is_instance_ready_for_contexts($1)', 'HAF instance', _timeout, _wait_time);
END
$BODY$
LANGUAGE plpgsql VOLATILE;

--- Allows to wait (until specified _timeout) until hive.are_core_indexes_created( _table_name, _index_name ) holds,
--- e.g. before a processing step that needs a core index deferred by psql-massive-index-policy=keep-monotonic.
--- Raises exception on _timeout, or when the table or the index is unknown.
CREATE OR REPLACE FUNCTION hive.wait_for_core_indexes(IN _context_names hive.contexts_group, IN _table_name TEXT, IN _index_name TEXT DEFAULT NULL, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
RETURNS VOID
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_instance_condition(
      _context_names
    , format( 'hive.are_core_indexes_created( %L, %L )', _table_name, _index_name )
    , format( 'core indexes of %s%s', _table_name, COALESCE( ' (' || _index_name || ')', '' ) )
    , _timeout
    , _wait_time
  );
END
$BODY$
LANGUAGE plpgsql VOLATILE;

CREATE OR REPLACE FUNCTION hive.find_next_event( _contexts hive.contexts_group )
    RETURNS hafd.events_queue
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __curent_events_id hafd.events_queue.id%TYPE;
    __newest_irreversible_block_num hafd.blocks.num%TYPE;
    __current_context_block_num hafd.blocks.num%TYPE;
    __current_context_irreversible_block hafd.blocks.num%TYPE;
    __current_fork_id hafd.fork.id%TYPE;
    __lead_context hafd.context_name := _contexts[ 1 ];
    __result hafd.events_queue%ROWTYPE;
    __max_event_id_to_search hafd.events_queue.id%TYPE;
    __max_fork_id_in_range hafd.fork.id%TYPE;
BEGIN
    SELECT hc.events_id
         , hc.current_block_num
         , hc.irreversible_block
         , hc.fork_id
    INTO __curent_events_id, __current_context_block_num, __current_context_irreversible_block, __current_fork_id
    FROM hafd.contexts hc WHERE hc.name = __lead_context;
    SELECT consistent_block INTO __newest_irreversible_block_num FROM hafd.hive_state;

    -- hived can at any moment commit new events
    -- because of read committed, we need to be ready such situations
    -- and limit possible events id to max. from the moment of starting the function
    -- newly committed events will be process in the next  iteration of an application loop
    SELECT heq.id INTO __max_event_id_to_search
    FROM hafd.events_queue heq
    WHERE heq.id != hive.unreachable_event_id()
    ORDER BY heq.id DESC LIMIT 1;

    ASSERT __max_event_id_to_search IS NOT NULL, 'Lack of the event 0, it has to be in the queue';

    IF __current_context_block_num <= __current_context_irreversible_block  AND  __newest_irreversible_block_num IS NOT NULL THEN
        -- here we are sure that context only processing irreversible blocks, we can continue
        -- processing irreversible blocks or find next event after irreversible
        -- first of all update fork id, for forks in already irreversible block range
        SELECT MAX(hf.id) INTO __max_fork_id_in_range
        FROM hafd.fork hf
        WHERE hf.block_num <= __newest_irreversible_block_num
        AND hf.id > __current_fork_id;

        UPDATE hafd.contexts hc
        SET fork_id = COALESCE( __max_fork_id_in_range, fork_id )
        WHERE hc.name = ANY( _contexts );

        SELECT * INTO  __result
        FROM hafd.events_queue heq
        WHERE heq.block_num > __newest_irreversible_block_num
              AND heq.event != 'BACK_FROM_FORK'
              AND heq.id >= __curent_events_id
              AND heq.id <= __max_event_id_to_search
        ORDER BY heq.id LIMIT 1;

        IF __result IS NULL THEN
            -- there is no reversible blocks event
            -- the last possible event are MASSIVE_SYNC(__newest_irreversible_block_num) or NEW_IRREVERSIBLE(__newest_irreversible_block_num)
            SELECT * INTO  __result
            FROM hafd.events_queue heq
            WHERE heq.block_num = __newest_irreversible_block_num
              AND ( heq.event = 'MASSIVE_SYNC' OR heq.event = 'NEW_IRREVERSIBLE' )
              AND heq.id <= __max_event_id_to_search
            ORDER BY heq.id LIMIT 1;

            IF __result IS NOT NULL AND __result.id = __curent_events_id THEN
                -- when there is no event than recently processed
                RETURN NULL;
            END IF;
        END IF;
    ELSE
        ---- find next event
        SELECT * INTO __result
        FROM hafd.events_queue heq
        WHERE heq.id > __curent_events_id AND heq.id <= __max_event_id_to_search
        ORDER BY id LIMIT 1;
    END IF;

    IF __result IS NOT NULL THEN
        UPDATE hafd.contexts
        SET events_id = __result.id
        WHERE name =ANY( _contexts );
    END IF;

    RETURN __result;
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.squash_fork_events( _contexts hive.contexts_group )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __next_fork_event_id BIGINT;
    __next_fork_block_num INT;
    __context_current_block_num INT;
    __context_id hafd.contexts.id%TYPE;
    __cannot_jump BOOL:= TRUE;
    __lead_context hafd.context_name := _contexts[ 1 ];
BEGIN
    -- first find a newer fork nearest current block
    SELECT heq.id, heq.block_num, hc.current_block_num, hc.id INTO __next_fork_event_id, __next_fork_block_num, __context_current_block_num, __context_id
    FROM hafd.events_queue heq
    JOIN hafd.fork hf ON hf.id = heq.block_num
    JOIN hafd.contexts hc ON hc.events_id < heq.id AND hc.current_block_num >= hf.block_num
    WHERE heq.event = 'BACK_FROM_FORK' AND hc.name = __lead_context
    ORDER BY hf.block_num ASC, heq.id DESC
    LIMIT 1;

    -- no newer fork, nothing to do
    IF __next_fork_event_id IS NULL THEN
        RETURN;
    END IF;

    -- there may be NEW_IRREVERSIBLE or MASSIVE_SYNC in the range
    SELECT EXISTS (
        SELECT 1
        FROM hafd.events_queue heq
        JOIN hafd.contexts hc ON heq.id < __next_fork_event_id AND heq.id > hc.events_id
        WHERE ( heq.event = 'NEW_IRREVERSIBLE' OR heq.event = 'MASSIVE_SYNC' ) AND hc.name = _contexts[1]
    )
    INTO __cannot_jump;

    IF __cannot_jump THEN
        RETURN;
    END IF;

    UPDATE hafd.contexts
    SET events_id = __next_fork_event_id - 1 -- -1 because we pretend that we stay just before the next fork
    WHERE name =ANY(_contexts);
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.update_irreversible( _contexts hive.contexts_group )
    RETURNS VOID
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __next_irreversible_event_id BIGINT;
    __irreversible_block_num INT;
    __current_block_num INT;
    __newest_irreversible_block_num INT;
    __context_event_id hafd.events_queue.id%TYPE := 0;
    __next_bff_event_id BIGINT;
    __event_block_num INT;
    __lead_context hafd.context_name := _contexts[ 1 ];
BEGIN
    SELECT hc.events_id, hc.irreversible_block, hc.current_block_num
    INTO __context_event_id, __irreversible_block_num, __current_block_num
    FROM hafd.contexts as hc
    WHERE hc.name = __lead_context;

    SELECT consistent_block INTO __newest_irreversible_block_num FROM hafd.hive_state;

    IF __current_block_num <= __irreversible_block_num
       AND  __newest_irreversible_block_num IS NOT NULL THEN
        PERFORM hive.context_set_irreversible_block( contexts.*, __newest_irreversible_block_num )
        FROM unnest( _contexts ) as contexts;
        RETURN;
    END IF;

    SELECT heq.id INTO __next_bff_event_id
    FROM hafd.events_queue heq
    WHERE heq.id > __context_event_id
      AND heq.event = 'BACK_FROM_FORK'
    ORDER BY heq.id
    LIMIT 1
    ;

    -- first find a newer massive_sync nearest current block
    SELECT heq.id, heq.block_num
    INTO __next_irreversible_event_id, __event_block_num
    FROM hafd.events_queue heq
    JOIN hafd.contexts hc ON COALESCE( hc.events_id, 1 ) < heq.id -- 1 because we don't want squash only the first event
    WHERE ( heq.event = 'MASSIVE_SYNC' OR heq.event = 'NEW_IRREVERSIBLE' )
      AND heq.id < COALESCE( __next_bff_event_id, hive.unreachable_event_id() )
      AND heq.block_num > __irreversible_block_num
      AND hc.name = __lead_context
    ORDER BY heq.id DESC
    LIMIT 1;

    -- no newer irreversible
    IF __next_irreversible_event_id IS NULL THEN
        RETURN;
    END IF;

    PERFORM hive.context_set_irreversible_block( contexts.*, __event_block_num )
    FROM unnest( _contexts ) as contexts;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.squash_end_massive_sync_events( _contexts hive.contexts_group )
    RETURNS BOOL
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __next_massive_sync_event_id BIGINT;
    __context_current_block_num INT;
    __context_id hafd.contexts.id%TYPE;
    __irreversible_block_num INT;
    __before_next_massive_sync_event_id BIGINT := NULL;
    __lead_context hafd.context_name := _contexts[ 1 ];
    __event_type hafd.event_type := NULL;
    __context_event_id hafd.events_queue.id%TYPE := 0;
    __need_to_remove_reversible_data BOOLEAN := FALSE;
BEGIN
    -- first find a newer massive_sync nearest current block
    SELECT heq.id, hc.current_block_num, hc.id, hc.irreversible_block, heq.event
    INTO __next_massive_sync_event_id, __context_current_block_num, __context_id, __irreversible_block_num, __event_type
    FROM hafd.events_queue heq
    JOIN hafd.contexts hc ON COALESCE( hc.events_id, 1 ) < heq.id -- 1 because we don't want squash only the first event
    WHERE ( heq.event = 'MASSIVE_SYNC' ) AND hc.name = _contexts[1]
    ORDER BY heq.id DESC
    LIMIT 1;

    SELECT hc.current_block_num, hc.events_id
    INTO __context_current_block_num, __context_event_id
    FROM hafd.contexts hc
    WHERE hc.name = __lead_context
    ;

    -- no newer MASSIVE_SYNC, nothing to do
    IF __next_massive_sync_event_id IS NULL THEN
            RETURN FALSE;
    END IF;

    -- if in squashed events, there is a fork event it would be better to immediately drop reversible data
    SELECT TRUE INTO __need_to_remove_reversible_data
    FROM hafd.events_queue heq
    WHERE heq.id > __context_event_id
      AND heq.id < __next_massive_sync_event_id
      AND heq.event = 'BACK_FROM_FORK'
    ;

    IF __need_to_remove_reversible_data = TRUE THEN
        PERFORM hive.context_back_from_fork( ctx.*, __irreversible_block_num ) FROM unnest(_contexts) ctx;
    END IF;

    SELECT MAX( heq.id ) INTO __before_next_massive_sync_event_id
    FROM hafd.events_queue heq WHERE heq.id < __next_massive_sync_event_id;

    UPDATE hafd.contexts
    SET events_id = __before_next_massive_sync_event_id -- it may be null if there is no events before the massive sync
    WHERE name =ANY( _contexts );
    RETURN TRUE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.squash_events( _contexts hive.contexts_group )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __current_event_id hafd.events_queue.id%TYPE;
BEGIN
    SELECT hc.events_id INTO __current_event_id FROM hafd.contexts hc WHERE hc.name = _contexts[ 1 ];

    -- do not squash not initialzed context
    IF __current_event_id = 0  THEN
            RETURN;
    END IF;

    PERFORM hive.update_irreversible( _contexts );

    IF NOT hive.squash_end_massive_sync_events( _contexts ) THEN
        PERFORM hive.squash_fork_events( _contexts );
    END IF;
END;
$BODY$
;

DROP TYPE IF EXISTS hive.blocks_range CASCADE;
CREATE TYPE hive.blocks_range AS (
    first_block INT
    , last_block INT
    );


DROP TYPE IF EXISTS hive.context_state CASCADE;
CREATE TYPE hive.context_state AS (
      current_block_num INT
    , is_attached BOOL
    , irreversible_block_num INT
    , next_event_id BIGINT
    , next_event_type hafd.event_type
    , next_event_block_num INT
);



CREATE OR REPLACE FUNCTION hive.squash_and_get_state( _contexts hive.contexts_group )
    RETURNS hive.context_state
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
    DECLARE
        __context_state hive.context_state;
        __lead_context hafd.context_name := _contexts[ 1 ];
        __hive_sync_state hafd.sync_state;
    BEGIN
        PERFORM hive.squash_events( _contexts );

        SELECT hive.get_sync_state() INTO __hive_sync_state;

        SELECT
               hac.current_block_num
             , hca.is_attached
             , hac.irreversible_block
        FROM hafd.contexts hac
        JOIN hafd.contexts_attachment hca ON hca.context_id = hac.id
        WHERE hac.name = __lead_context
        INTO __context_state;

        IF __context_state.current_block_num IS NULL THEN
            RAISE EXCEPTION 'No context with name %', __lead_context;
        END IF;

        SELECT * INTO __context_state.next_event_id, __context_state.next_event_type,  __context_state.next_event_block_num
        FROM hive.find_next_event( _contexts );

        RETURN __context_state;
    END;
$BODY$
;

-- Returns
-- Null -> ask again without waiting
-- negative range -> no block to process, need to wait for next live block
-- positive range (including 0 size) -> range of blocks to process
-- _block_limit: highest block that may be delivered (dependency gating, see
-- hive.app_dependencies_block_limit); NULL for no limit. Events that would move the
-- context past it are left unconsumed and a negative range is returned instead.
CREATE OR REPLACE FUNCTION hive.app_process_event( _context TEXT, _context_state hive.context_state, _block_limit INT = NULL )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __next_block_to_process INT;
    __last_block_to_process INT;
    __fork_id BIGINT;
    __result hive.blocks_range;
    __next_event_block_num INT;
    __irreversible_head_block INT;
BEGIN
    -- TODO(@Mickiewicz): get context id to do not repeat searching by name
    CASE _context_state.next_event_type
        WHEN 'BACK_FROM_FORK' THEN
            SELECT hf.id, hf.block_num INTO __fork_id, __next_event_block_num
            FROM hafd.fork hf
            WHERE hf.id = _context_state.next_event_block_num; -- block_num for BFF events = fork_id

            PERFORM hive.context_back_from_fork( _context, __next_event_block_num );

            UPDATE hafd.contexts
            SET
                current_block_num = __next_event_block_num
              , fork_id = __fork_id
            WHERE name = _context;
            RETURN NULL;
        WHEN 'NEW_IRREVERSIBLE' THEN
        --    RETURN NULL;
        WHEN 'MASSIVE_SYNC' THEN
        -- no RETURN here because code after the case will continue processing irreversible blocks only
        WHEN 'NEW_BLOCK' THEN
            ASSERT  _context_state.next_event_block_num > _context_state.current_block_num, 'We could not process block without consume event';
            IF _context_state.next_event_block_num > _block_limit THEN
                -- a dependency has not committed this block yet: keep the event for later.
                -- hive.find_next_event has already moved events_id onto it. Above the irreversible
                -- block it searches only after events_id, so put the context back on the event it
                -- was on (the one just before), or the next iteration skips this block and sees a
                -- hole in the reversible range; at or below it, it searches from events_id itself
                IF _context_state.current_block_num > _context_state.irreversible_block_num THEN
                    UPDATE hafd.contexts
                    SET events_id = ( SELECT MAX( heq.id ) FROM hafd.events_queue heq WHERE heq.id < _context_state.next_event_id )
                    WHERE name = _context;
                END IF;

                __result.first_block = -1;
                __result.last_block = -2;
                RETURN __result;
            END IF;
            IF _context_state.next_event_block_num = ( _context_state.current_block_num + 1 ) THEN
                UPDATE hafd.contexts
                SET current_block_num = _context_state.next_event_block_num
                WHERE name = _context;

                __result.first_block = _context_state.next_event_block_num;
                __result.last_block = _context_state.next_event_block_num;
                RETURN __result ;
            END IF;
            -- it is impossible to have hole between __current_block_num and NEW_BLOCK event block_num
            -- when __current_block_num is not irreversible; the context's stored irreversible block
            -- may lag the chain (it is set at its previous iteration), so check against the irreversible
            -- head and bring the stored value up to it for the irreversible range processed below
            IF _context_state.current_block_num > _context_state.irreversible_block_num THEN
                SELECT hs.consistent_block INTO __irreversible_head_block FROM hafd.hive_state hs;
                ASSERT _context_state.current_block_num <= __irreversible_head_block, 'current_block_num is reversible!';
                PERFORM hive.context_set_irreversible_block( _context, __irreversible_head_block );
            END IF;
        ELSE
        END CASE;

    -- if there is no event or we still process irreversible blocks
    SELECT LEAST( hc.irreversible_block, _block_limit ) INTO _context_state.irreversible_block_num
    FROM hafd.contexts hc WHERE hc.name = _context;

    SELECT MIN( hb.num ), MAX( hb.num )
    FROM hafd.blocks hb
    WHERE hb.num > _context_state.current_block_num AND hb.num <= _context_state.irreversible_block_num
    INTO __next_block_to_process, __last_block_to_process;

    IF __next_block_to_process IS NULL THEN
        -- There is no new and expected block, needs to wait for a new block
        __result.first_block = -1;
        __result.last_block = -2;
        RETURN __result;
    END IF;

    UPDATE hafd.contexts
    SET current_block_num = __next_block_to_process
    WHERE name = _context;

    __result.first_block = __next_block_to_process;
    __result.last_block = __last_block_to_process;
    RETURN __result;
END;
$BODY$
;

-- Returns
-- Null -> ask again without waiting
-- negative range -> no block to process, need to wait for next live block
-- positive range (including 0 size) -> range of blocks to process
-- _block_limit: see hive.app_process_event
CREATE OR REPLACE FUNCTION hive.app_process_event_non_forking( _context hafd.context_name, _context_state hive.context_state, _block_limit INT = NULL )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __next_block_to_process INT;
    __last_block_to_process INT;
    __result hive.blocks_range;
BEGIN
    SELECT MIN( hb.num ), MAX( hb.num )
    FROM hafd.blocks hb
    WHERE hb.num > _context_state.current_block_num AND hb.num <= LEAST( _context_state.irreversible_block_num, _block_limit )
    INTO __next_block_to_process, __last_block_to_process;

    IF __next_block_to_process IS NULL THEN
        -- There is no new and expected block, needs to wait for a new block
        __result.first_block = -1;
        __result.last_block = -2;
        RETURN __result;
    END IF;

    UPDATE hafd.contexts
    SET current_block_num = __next_block_to_process
    WHERE name = _context;

    __result.first_block = __next_block_to_process;
    __result.last_block = __last_block_to_process;

    RETURN __result;
END;
$BODY$
;

-- Returns the next range of blocks, NULL to ask again at once, or an empty range
-- (first_block > last_block) when there is no block yet: the caller then waits with
-- hive.app_wait_for_new_block, in a transaction of its own when it can (see
-- hive.app_next_iteration), so the wait holds no lock on hafd.contexts.
-- _wait: unused, the caller decides whether to wait.
-- _block_limit: highest block that may be delivered (see hive.app_process_event).
CREATE OR REPLACE FUNCTION hive.app_next_block_forking_app( _context_names hive.contexts_group, _wait BOOLEAN = TRUE, _block_limit INT = NULL )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __context_state hive.context_state;
    __result hive.blocks_range[];
BEGIN
    PERFORM hive.wait_for_ready_instance_for_contexts(_context_names, '178000000 years'::interval);
    SELECT * FROM hive.squash_and_get_state( _context_names ) INTO __context_state;

    SELECT ARRAY_AGG( hive.app_process_event(contexts.*, __context_state, _block_limit) ) INTO __result
    FROM unnest( _context_names ) as contexts;

    RETURN __result[1];
END;
$BODY$
;

-- Returns as hive.app_next_block_forking_app.
-- _wait: while hived replays with pruning enabled the next irreversible block is
--        expected within milliseconds, so a caller that waits polls here for up to
--        1.5 s instead of going through its main loop again; hived compacts
--        hafd.contexts only while live, so this short wait is harmless to it.
-- _block_limit: see hive.app_next_block_forking_app
CREATE OR REPLACE FUNCTION hive.app_next_block_non_forking_app( _context_names hive.contexts_group, _wait BOOLEAN = TRUE, _block_limit INT = NULL )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __result hive.blocks_range[];
    __context_state hive.context_state;
    __hive_sync_state hafd.sync_state;
    __i INTEGER := 0;
    __is_pruning_enabled BOOLEAN := FALSE;
BEGIN
    PERFORM hive.wait_for_ready_instance_for_contexts(_context_names, '178000000 years'::interval);
    SELECT hive.is_pruning_enabled() INTO __is_pruning_enabled;

    FOR __i IN 1..150 LOOP
        SELECT * FROM hive.squash_and_get_state( _context_names ) INTO __context_state;

        SELECT ARRAY_AGG( hive.app_process_event_non_forking(contexts.*, __context_state, _block_limit) ) INTO __result
        FROM unnest( _context_names ) as contexts;

        SELECT hive.get_sync_state() INTO __hive_sync_state;

        IF NOT( __result[1].first_block > __result[1].last_block )
           OR NOT _wait
           OR _block_limit IS NOT NULL
           OR NOT __is_pruning_enabled
           OR (__hive_sync_state != 'REINDEX'::hafd.sync_state
               AND __hive_sync_state != 'P2P'::hafd.sync_state
           )
        THEN
            RETURN __result[1];
        END IF;

        PERFORM pg_sleep( 0.01 );
    END LOOP;
    RETURN NULL;
END;
$BODY$;

-- Body of hive.app_next_block without the wait for a block: returns the next
-- range, NULL to ask again at once, or an empty range (first_block > last_block)
-- when there is no block yet and the caller should wait with
-- hive.app_wait_for_new_block.
-- _block_limit: highest block that may be delivered, NULL for no limit.
CREATE OR REPLACE FUNCTION hive.app_find_next_block( _context_names hive.contexts_group, _wait BOOLEAN, _block_limit INT )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __hive_sync_state hafd.sync_state;
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _context_names );

    -- prevent auto-detaching the context when app is actively asking for new blocks
    UPDATE hafd.contexts
    SET last_active_at = NOW()
    WHERE name =ANY(_context_names);

    PERFORM hive.register_pending_custom_json_type_indexes( _context_names );

    IF hive.app_is_paused( _context_names ) THEN
        IF _wait THEN
            PERFORM pg_sleep( 1 );
        END IF;
        RETURN NULL;
    END IF;

    SELECT hive.get_sync_state() INTO __hive_sync_state;

    -- if there there is  registered table for given context
    -- In lite mode, always use the non-forking path (defense-in-depth)
    -- Detached early contexts process irreversible blocks while hived replays, see hive.app_next_iteration
    IF NOT hive.is_lite_mode() AND hive.app_are_forking( _context_names ) AND ( __hive_sync_state = 'LIVE' OR NOT hive.is_pruning_enabled() )
       AND ( hive.is_instance_ready() OR hive.app_context_are_attached( _context_names ) )
    THEN
        RETURN hive.app_next_block_forking_app( _context_names, _wait, _block_limit );
    END IF;

    RETURN hive.app_next_block_non_forking_app( _context_names, _wait, _block_limit );
END;
$BODY$
;

-- Waits for the next block after hive.app_next_block_forking_app /
-- hive.app_next_block_non_forking_app found none.
-- _block_limit: the dependency limit the block was searched with. Dependency
-- progress does not NOTIFY, so a gated application polls with a short sleep.
-- Otherwise the wait ends on a NOTIFY on haf_new_block / haf_new_irreversible
-- (hive.push_block, hive.set_irreversible, hive.push_block_lite), which
-- hive.app_next_iteration has subscribed to; the 4 s timeout (> 3 s block
-- interval) is the fallback while the LISTEN is not committed yet and a safety
-- net for missed signals.
-- Issue #341 mitigation for eternal CALL main() sessions: they never return to
-- idle, so they can never consume their LISTEN notifications and PostgreSQL
-- keeps re-signalling them as queue laggards -- the latch wake can fire hundreds
-- of times per second, turning the empty-iteration path into a busy-spin. Floor
-- latch-woken empty iterations at 0.25 s (a genuine timeout needs no extra
-- sleep). Applications run by a driver with _wait => FALSE never get here.
CREATE OR REPLACE FUNCTION hive.app_wait_for_new_block( _block_limit INT )
    RETURNS VOID
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF _block_limit IS NOT NULL THEN
        PERFORM pg_sleep( 0.25 );
        RETURN;
    END IF;

    IF hive.wait_for_new_block( 4000 ) THEN
        PERFORM pg_sleep( 0.25 );
    END IF;
END;
$BODY$
;

-- hive.app_next_iteration gets its blocks from hive.app_next_block (with its own
-- _wait), which setups such as hivemind's CI mocks wrap to shape the ranges an
-- application is given, but waits for a block itself, after a COMMIT. Between
-- hive.app_begin_deferred_wait and hive.app_end_deferred_wait, in one transaction,
-- hive.app_next_block that finds no block yet records it instead of waiting
-- (hive.app_defer_wait_for_new_block); hive.app_end_deferred_wait returns whether
-- it did and ends the deferral.
CREATE OR REPLACE FUNCTION hive.app_begin_deferred_wait()
    RETURNS VOID
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM set_config( 'hive.app_next_block_wait', 'deferred', TRUE );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_defer_wait_for_new_block()
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF current_setting( 'hive.app_next_block_wait', TRUE ) IS DISTINCT FROM 'deferred' THEN
        RETURN FALSE;
    END IF;

    PERFORM set_config( 'hive.app_next_block_wait', 'no_block', TRUE );
    RETURN TRUE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_end_deferred_wait()
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __no_block BOOLEAN := current_setting( 'hive.app_next_block_wait', TRUE ) = 'no_block';
BEGIN
    PERFORM set_config( 'hive.app_next_block_wait', '', TRUE );
    RETURN COALESCE( __no_block, FALSE );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.update_one_state_providers( _first_block hafd.blocks.num%TYPE, _last_block hafd.blocks.num%TYPE, _state_provider hafd.state_providers, _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    EXECUTE format(
          'SELECT hive.update_state_provider_%s( %s, %s, %L )'
        , _state_provider, _first_block, _last_block, _context
    );

    UPDATE hafd.contexts
    SET last_active_at = NOW()
    WHERE name = _context;
END;
$BODY$
;


-- =============================================================================
-- App-scoped index management API
-- =============================================================================
-- These functions allow HAF applications to manage their own registered indexes
-- during massive sync (drop for fast bulk inserts, restore afterward).
--
-- Unlike the hived-only functions (hive.save_and_drop_indexes_constraints,
-- hive.restore_indexes), these are:
--   1. Scoped by context — apps can only touch indexes they registered
--   2. SECURITY DEFINER — so app roles can write to hafd.indexes_constraints
--   3. Selective — only drop/restore registered indexes, never PKs or
--      unique constraints
--
-- Authorization: automatically granted to hive_applications_group via the
-- existing blanket GRANT on hive schema functions (authorization.sql).
-- =============================================================================

-- -----------------------------------------------------------------------------
-- App-scoped index management API
-- -----------------------------------------------------------------------------
-- hive.app_register_index_dependency(context, command)
--
-- Register an application index with HAF's index lifecycle management.
-- The index will be tracked in hafd.indexes_constraints, enabling the app
-- to drop it during massive sync and restore it afterward.
--
-- Wrapper around hive.register_index_dependency that uses SECURITY DEFINER
-- to allow app roles to write to hafd.indexes_constraints.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_register_index_dependency(
    _context_name TEXT,
    _create_index_command TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
BEGIN
    PERFORM hive.register_index_dependency(_context_name, _create_index_command);
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_remove_index_dependencies(context)
--
-- Remove the given context from every index dependency it registered, dropping
-- indexes no other context (including HAF itself, context 0) still depends on.
--
-- Wrapper around hive.remove_index_dependencies that uses SECURITY DEFINER
-- to allow app roles to write to hafd.indexes_constraints. Raises an
-- insufficient_privilege error unless the caller can impersonate the
-- context's owner (or already holds write access to hafd.indexes_constraints).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_remove_index_dependencies(
    _context_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __owner NAME;
BEGIN
    SELECT owner INTO __owner
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __owner IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    -- Under SECURITY DEFINER current_user is the function owner, so the
    -- caller is identified by session_user. That is never weaker than the
    -- caller's effective role: a non-superuser session can only SET ROLE to
    -- roles session_user is a member of.
    IF NOT hive.can_impersonate( session_user, __owner )
       AND NOT has_table_privilege( session_user, 'hafd.indexes_constraints', 'UPDATE, DELETE' ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot remove its index dependencies', session_user, _context_name
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    PERFORM hive.remove_index_dependencies(_context_name);
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_save_and_drop_indexes(context)
--
-- Drop all indexes registered by the given context.
-- Only touches indexes where this context_id is in the contexts array
-- and status is not already 'missing'. Never drops PKs or unique constraints.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_save_and_drop_indexes(
    _context_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __r RECORD;
    __start_time TIMESTAMP;
    __duration INTERVAL;
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    FOR __r IN
        SELECT index_constraint_name, table_name
        FROM hafd.indexes_constraints
        WHERE __context_id = ANY(contexts)
          AND is_index = TRUE
          AND is_foreign_key = FALSE
          AND status != 'missing'
    LOOP
        __start_time := clock_timestamp();
        EXECUTE format('DROP INDEX IF EXISTS %s.%s', split_part(__r.table_name, '.', 1), __r.index_constraint_name);
        __duration := clock_timestamp() - __start_time;
        UPDATE hafd.indexes_constraints
        SET status = 'missing'
        WHERE table_name = __r.table_name
          AND index_constraint_name = __r.index_constraint_name;
        RAISE NOTICE 'Dropped index % (%.3fs)', __r.index_constraint_name, EXTRACT(EPOCH FROM __duration);
    END LOOP;
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_restore_indexes(context)
--
-- Restore all indexes registered by the given context that have
-- status = 'missing'. Runs the stored CREATE INDEX commands and updates
-- status through 'creating' -> 'created'. Runs ANALYZE on affected tables.
-- Requests a 'freeze' vacuum of every table registered in the context and of
-- its state-provider tables; hived runs them after the caller's transaction commits.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_restore_indexes(
    _context_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __r RECORD;
    __start_time TIMESTAMP;
    __duration INTERVAL;
    __tables_to_analyze TEXT[];
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    __tables_to_analyze := ARRAY[]::TEXT[];

    FOR __r IN
        SELECT index_constraint_name, command, table_name
        FROM hafd.indexes_constraints
        WHERE __context_id = ANY(contexts)
          AND is_index = TRUE
          AND is_foreign_key = FALSE
          AND status = 'missing'
    LOOP
        RAISE NOTICE 'Restoring index: %', __r.command;
        UPDATE hafd.indexes_constraints
        SET status = 'creating'
        WHERE table_name = __r.table_name
          AND index_constraint_name = __r.index_constraint_name;

        __start_time := clock_timestamp();
        EXECUTE __r.command;
        __duration := clock_timestamp() - __start_time;

        UPDATE hafd.indexes_constraints
        SET status = 'created'
        WHERE table_name = __r.table_name
          AND index_constraint_name = __r.index_constraint_name;

        RAISE NOTICE 'Index % created in %.3f seconds', __r.index_constraint_name, EXTRACT(EPOCH FROM __duration);

        IF NOT __r.table_name = ANY(__tables_to_analyze) THEN
            __tables_to_analyze := array_append(__tables_to_analyze, __r.table_name);
        END IF;
    END LOOP;

    -- ANALYZE all affected tables
    FOR __r IN SELECT unnest(__tables_to_analyze) AS tbl
    LOOP
        RAISE NOTICE 'Analyzing %', __r.tbl;
        EXECUTE format('ANALYZE %s', __r.tbl);
    END LOOP;

    -- Rewrites during massive sync (VACUUM FULL, SET LOGGED) leave insert-only tables
    -- without a visibility map, and autovacuum's insert threshold would not rebuild it for months.
    PERFORM hive.app_request_table_vacuum(rt.origin_table_schema, rt.origin_table_name, _kind => 'freeze')
    FROM hafd.registered_tables rt
    WHERE rt.context_id = __context_id;

    -- State-provider tables are filled in bulk by the same sync; a non-forking context does not register them.
    PERFORM hive.app_request_table_vacuum('hafd', sp.table_name, _kind => 'freeze')
    FROM (
        SELECT DISTINCT unnest(spr.tables) AS table_name
        FROM hafd.state_providers_registered spr
        WHERE spr.context_id = __context_id
    ) sp;
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_restore_indexes(context, table_name)
--
-- Per-table variant for parallel restore. Restores only indexes for the
-- given context that belong to the specified table. Table name must be
-- schema-qualified (e.g., 'myapp.my_table').
--
-- Usage pattern for parallel restore:
--   Thread 1: SELECT hive.app_restore_indexes('myapp', 'myapp.table_a');
--   Thread 2: SELECT hive.app_restore_indexes('myapp', 'myapp.table_b');
--
-- Requests a 'freeze' vacuum of the table, as the per-context variant does.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_restore_indexes(
    _context_name TEXT,
    _table_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __r RECORD;
    __start_time TIMESTAMP;
    __duration INTERVAL;
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    FOR __r IN
        SELECT index_constraint_name, command
        FROM hafd.indexes_constraints
        WHERE __context_id = ANY(contexts)
          AND table_name = _table_name
          AND is_index = TRUE
          AND is_foreign_key = FALSE
          AND status = 'missing'
    LOOP
        RAISE NOTICE 'Restoring index: %', __r.command;
        UPDATE hafd.indexes_constraints
        SET status = 'creating'
        WHERE table_name = _table_name
          AND index_constraint_name = __r.index_constraint_name;

        __start_time := clock_timestamp();
        EXECUTE __r.command;
        __duration := clock_timestamp() - __start_time;

        UPDATE hafd.indexes_constraints
        SET status = 'created'
        WHERE table_name = _table_name
          AND index_constraint_name = __r.index_constraint_name;

        RAISE NOTICE 'Index % created in %.3f seconds', __r.index_constraint_name, EXTRACT(EPOCH FROM __duration);
    END LOOP;

    EXECUTE format('ANALYZE %s', _table_name);

    PERFORM hive.app_request_table_vacuum(_table_name, _kind => 'freeze');
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_save_and_drop_foreign_keys(context, schema, table)
--
-- Discover foreign keys on the given table, save them to
-- hafd.indexes_constraints (scoped to the context), then drop them.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_save_and_drop_foreign_keys(
    _context_name TEXT,
    _table_schema TEXT,
    _table_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __command TEXT;
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    -- Discover and save foreign keys
    INSERT INTO hafd.indexes_constraints(
        index_constraint_name, table_name, command,
        is_constraint, is_index, is_foreign_key,
        contexts, status
    )
    SELECT
        DISTINCT ON (pgc.conname)
        pgc.conname,
        _table_schema || '.' || _table_name,
        'ALTER TABLE ' || tc.table_schema || '.' || tc.table_name
            || ' ADD CONSTRAINT ' || pgc.conname || ' '
            || pg_get_constraintdef(pgc.oid),
        FALSE,
        FALSE,
        TRUE,
        ARRAY[__context_id],
        'missing'
    FROM pg_constraint pgc
    JOIN pg_namespace nsp ON nsp.oid = pgc.connamespace
    JOIN information_schema.table_constraints tc
        ON pgc.conname = tc.constraint_name
        AND nsp.nspname = tc.constraint_schema
    WHERE tc.constraint_type = 'FOREIGN KEY'
      AND tc.table_schema = _table_schema
      AND tc.table_name = _table_name
    ON CONFLICT (index_constraint_name, table_name) DO UPDATE
    SET status = 'missing',
        contexts = CASE
            WHEN __context_id = ANY(hafd.indexes_constraints.contexts)
            THEN hafd.indexes_constraints.contexts
            ELSE array_append(hafd.indexes_constraints.contexts, __context_id)
        END;

    -- Drop the foreign keys
    FOR __command IN
        SELECT 'ALTER TABLE ' || _table_schema || '.' || _table_name
               || ' DROP CONSTRAINT IF EXISTS ' || index_constraint_name
        FROM hafd.indexes_constraints
        WHERE table_name = _table_schema || '.' || _table_name
          AND is_foreign_key = TRUE
          AND __context_id = ANY(contexts)
          AND status = 'missing'
    LOOP
        RAISE NOTICE 'Dropping FK: %', __command;
        EXECUTE __command;
    END LOOP;
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_restore_foreign_keys(context, table_name)
--
-- Restore foreign keys for the given context and table.
-- Table name must be schema-qualified (e.g., 'myapp.my_table').
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_restore_foreign_keys(
    _context_name TEXT,
    _table_name TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __r RECORD;
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    FOR __r IN
        SELECT index_constraint_name, command
        FROM hafd.indexes_constraints
        WHERE table_name = _table_name
          AND is_foreign_key = TRUE
          AND __context_id = ANY(contexts)
          AND status = 'missing'
    LOOP
        RAISE NOTICE 'Restoring FK: %', __r.command;
        EXECUTE __r.command;
        UPDATE hafd.indexes_constraints
        SET status = 'created'
        WHERE table_name = _table_name
          AND index_constraint_name = __r.index_constraint_name;
    END LOOP;
END;
$$;

-- -----------------------------------------------------------------------------
-- hive.app_check_indexes_created(context)
--
-- Returns TRUE if all indexes registered by the given context have
-- status = 'created'. Useful for health checks and sync validation.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION hive.app_check_indexes_created(
    _context_name TEXT
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
BEGIN
    SELECT id INTO __context_id
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    RETURN NOT EXISTS (
        SELECT 1
        FROM hafd.indexes_constraints
        WHERE __context_id = ANY(contexts)
          AND is_foreign_key = FALSE
          AND status != 'created'
    );
END;
$$;
