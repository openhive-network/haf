-- Migration: Add last_shadow_vacuum_block to application_loop_state if missing
-- This handles upgrades from versions before commit 5577ed554
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_attribute a
        JOIN pg_class c ON a.attrelid = c.oid
        JOIN pg_namespace n ON c.relnamespace = n.oid
        WHERE n.nspname = 'hafd'
        AND c.relname = 'application_loop_state'
        AND a.attname = 'last_shadow_vacuum_block'
    ) THEN
        ALTER TYPE hafd.application_loop_state ADD ATTRIBUTE last_shadow_vacuum_block INTEGER;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION hive.set_waiting_for_haf_stage(
    _contexts hive.contexts_group
)
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __placeholder BOOL;
BEGIN
    WITH updated_fun AS (
        UPDATE hafd.contexts ctx
            SET loop.current_stage = hafd.wait_for_haf_stage()
            WHERE ctx.name = ANY(_contexts)
            AND ( (ctx.loop).current_stage != hafd.wait_for_haf_stage() OR (ctx.loop).current_stage IS NULL)
            RETURNING hive.log_context( ctx.name, 'STATE_CHANGED'::hafd.context_event )
    ) SELECT True INTO __placeholder; -- workaround for forbidden PERFORM with CTE UPDATE
END;
$BODY$;

-- Stores hive.get_current_stage as the current stage of _contexts, logging STATE_CHANGED for each
-- context whose stage changes. Returns whether any changed.
CREATE OR REPLACE FUNCTION hive.update_current_stages( _contexts hive.contexts_group )
RETURNS BOOLEAN
LANGUAGE 'plpgsql'
VOLATILE
AS
$body$
DECLARE
    __changed INTEGER;
BEGIN
    WITH updated_fun AS (
        UPDATE hafd.contexts ctx
        SET loop.current_stage = stages.stage
        FROM hive.get_current_stage(_contexts) as stages
        WHERE ctx.name = stages.context
        AND ( (ctx.loop).current_stage != stages.stage OR (ctx.loop).current_stage IS NULL)
        RETURNING hive.log_context( ctx.name, 'STATE_CHANGED'::hafd.context_event )
    ) SELECT COUNT(*) INTO __changed FROM updated_fun; -- workaround for forbidden PERFORM with CTE UPDATE

    RETURN __changed > 0;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.analyze_stages(
      _contexts hive.contexts_group
    , _blocks_range hive.blocks_range
    , _head_block INTEGER
)
RETURNS void
LANGUAGE 'plpgsql'
VOLATILE
AS
$body$
DECLARE
    __number_of_blocks_to_sync INTEGER := (_blocks_range.last_block - _blocks_range.first_block);
BEGIN
    PERFORM hive.update_current_stages( _contexts );


    -- now is time to find number of blocks in one batch to process
    UPDATE hafd.contexts ctx
    SET   loop.size_of_blocks_batch = COALESCE(max_limit.blocks,1)
      , loop.end_block_range = ctx.current_block_num + __number_of_blocks_to_sync
      , loop.last_analyze_distance_to_head_block = COALESCE( _head_block, 0 ) - COALESCE( (ctx.loop).current_batch_end, 0 )
    FROM (
             SELECT MIN( (hc.loop).current_stage.blocks_limit_in_group )  as blocks
             FROM hafd.contexts hc
             WHERE hc.name = ANY( _contexts ) AND (hc.loop).current_stage != hafd.live_stage()
         ) as max_limit
    WHERE ctx.name = ANY( _contexts );
END;
$body$;

CREATE OR REPLACE FUNCTION hive.is_stages_analyze_required(
          _lead_context_state hafd.application_loop_state
        , _current_head_block INTEGER
)
    RETURNS BOOL
    LANGUAGE 'plpgsql'
    IMMUTABLE
AS
$body$
BEGIN
    RETURN
          -- we did not start any iteration
          _lead_context_state IS NULL
          -- we are in wait_for_haf stage
       OR _lead_context_state.current_stage = hafd.wait_for_haf_stage()
          -- end of range processing. actually this is decisive if we need to call again app_next_block
       OR _lead_context_state.end_block_range <= _lead_context_state.current_batch_end
          -- distance to head block grew instead become smaller
       OR _lead_context_state.last_analyze_distance_to_head_block < ( _current_head_block - _lead_context_state.current_batch_end );
END;
$body$;

-- Called by hive.app_next_iteration when hive.app_next_block has no block for _contexts. The stage
-- is otherwise selected only when a block arrives, so a context whose last analysis ran while hived
-- replayed (its distance then measured to the estimated hive head) would keep that stage at a head
-- that no longer moves, as after a replay to a stop block. Once HAF is LIVE and the lead context
-- has reached HAF's consistent head, the stage is selected again and the attachment follows it.
-- A context held below the head (a dependency, the operation stage hold) is left as it is.
CREATE OR REPLACE FUNCTION hive.update_stages_at_head( _contexts hive.contexts_group, _sync_state hafd.sync_state )
RETURNS void
LANGUAGE 'plpgsql'
VOLATILE
AS
$body$
BEGIN
    IF _sync_state IS DISTINCT FROM 'LIVE'
       OR hive.app_get_current_block_num( _contexts[ 1 ] ) < COALESCE( hive.get_irreversible_head_block(), 0 )
    THEN
        RETURN;
    END IF;

    IF hive.update_current_stages( _contexts ) THEN
        PERFORM hive.update_attachment( _contexts );
    END IF;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.is_livesync( _contexts hive.contexts_group )
    RETURNS BOOL
    LANGUAGE 'plpgsql'
    STABLE
AS
$body$
DECLARE
    __result BOOLEAN := FALSE;
BEGIN
    -- livesync only when all stages are livesync
    SELECT ( COUNT(*) = CARDINALITY(_contexts) ) INTO __result
    FROM hafd.contexts hc
    WHERE hc.name = ANY(_contexts)
        AND (hc.loop).current_stage = hafd.live_stage()
    ;

    RETURN __result;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.update_attachment( _contexts hive.contexts_group )
    RETURNS VOID
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$body$
BEGIN
    -- contexts processing blocks while hived replays (hive.app_context_set_early_block_processing)
    -- stay detached until the instance is ready, see hive.app_next_iteration
    IF hive.is_livesync(_contexts) AND hive.is_instance_ready()
    THEN -- ensures that contexts are attached
        IF NOT hive.app_context_are_attached( _contexts )
        THEN
            PERFORM hive.app_context_attach( _contexts );
        END IF;
    ELSE -- ensures that contexts are detached
        IF hive.app_context_are_attached( _contexts )
        THEN
            PERFORM hive.app_context_detach( _contexts );
        END IF;
    END IF;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.get_irreversible_head_block()
    RETURNS INTEGER
    LANGUAGE 'plpgsql'
    STABLE
AS
$body$
DECLARE
    __result INTEGER;
BEGIN
    SELECT consistent_block
    FROM hafd.hive_state hs
    INTO __result;

    RETURN __result;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.get_estimated_hive_head_block()
    RETURNS INTEGER
    LANGUAGE 'plpgsql'
    STABLE
AS
$body$
DECLARE
    __result INTEGER;
BEGIN
    SELECT EXTRACT(EPOCH FROM (now() - hb.created_at))::INT / 3 + hb.num INTO __result
    FROM hafd.blocks hb
    JOIN hafd.hive_state hs ON hs.consistent_block = hb.num
    LIMIT 1;

    RETURN __result;
END;
$body$;

CREATE OR REPLACE FUNCTION hive.get_current_stage_name( _context hafd.context_name )
    RETURNS hafd.stage_name
    LANGUAGE 'plpgsql'
    STABLE
AS
$body$
DECLARE
    __result hafd.stage_name;
BEGIN
    -- when context name is wrong an exception will be thrown
    -- NULL result means that state is not known yet
    SELECT (ctx.loop).current_stage.name INTO __result
    FROM hafd.contexts ctx
    WHERE ctx.id = hive.get_context_id( _context );

    RETURN __result;
END;
$body$;


-- Periodic maintenance an application loop performs between transactions: VACUUM
-- FULL of the shadow tables every 1200 blocks during live sync (the shadow tables
-- see one row per changed row and are cleaned by hive.app_context_set_irreversible
-- ... which leaves them bloated without this). Runs on its own connection, so it
-- must be called outside the application's transaction: hive.app_next_iteration
-- does this right after its COMMIT for the classic eternal CALL main() loops; a
-- block-processing driver that owns the transaction (see Readme) calls it itself
-- after committing an iteration. Returns TRUE when a vacuum was performed.
CREATE OR REPLACE FUNCTION hive.app_perform_maintenance( _contexts hive.contexts_group )
    RETURNS BOOLEAN
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __lead_context_name hafd.context_name := _contexts[ 1 ];
    __current_block_num INTEGER;
    __last_shadow_vacuum_block INTEGER;
BEGIN
    SELECT current_block_num, (loop).last_shadow_vacuum_block
    INTO __current_block_num, __last_shadow_vacuum_block
    FROM hafd.contexts WHERE name = __lead_context_name;

    IF hive.is_lite_schema() OR NOT hive.is_livesync( _contexts )
       OR __current_block_num % 1200 != 0
       OR ( __last_shadow_vacuum_block IS NOT NULL AND __current_block_num <= __last_shadow_vacuum_block )
    THEN
        RETURN FALSE;
    END IF;

    PERFORM hive.vacuum_shadow_table( rt.shadow_table_name )
    FROM hafd.registered_tables AS rt
    JOIN hafd.contexts AS c ON rt.context_id = c.id
    WHERE c.name = __lead_context_name;

    UPDATE hafd.contexts ctx
    SET loop.last_shadow_vacuum_block = __current_block_num
    WHERE ctx.name = ANY( _contexts );

    RETURN TRUE;
END;
$BODY$
;

-- Holds hived's compaction of hafd.contexts back until the current transaction
-- ends, and waits for one in progress; see hive.contexts_compaction_gate_key.
CREATE OR REPLACE FUNCTION hive.app_enter_contexts_gate()
    RETURNS VOID
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM pg_advisory_xact_lock_shared( hive.contexts_compaction_gate_key() );
END;
$BODY$
;

-- _wait: TRUE (default) waits inside the database for the next block when there
--        is nothing to process, as the classic eternal CALL main() loops expect.
--        When the procedure may commit (see __had_prior_xact) it commits before
--        waiting, so the wait holds no lock on hafd.contexts and does not keep
--        hived from compacting it.
--        FALSE returns NULL immediately; the caller then idles on its own
--        connection until a NOTIFY on haf_new_block / haf_new_irreversible
--        arrives (see Readme: block processing drivers).
-- Applications registered with hive.app_register get NULL while paused, and are
-- never given a block that one of their dependencies has not committed yet.
CREATE OR REPLACE PROCEDURE hive.app_next_iteration( _contexts hive.contexts_group, _blocks_range OUT hive.blocks_range, _override_max_batch INTEGER = NULL, _limit INTEGER = NULL, _wait BOOLEAN = TRUE )
LANGUAGE 'plpgsql'
AS
$body$
DECLARE
    __lead_context_name hafd.context_name := _contexts[ 1 ];
    __lead_context_state hafd.application_loop_state;
    __now TIMESTAMP := NOW();
    __previous_active_at_time TIMESTAMP;
    __hive_sync_state hafd.sync_state;
    __had_prior_xact BOOLEAN;
    __block_limit INTEGER;
    __skip_attach BOOLEAN;
BEGIN
    -- Whether the caller invoked us with a transaction already carrying an
    -- assigned XID. This is the same condition that has always gated the
    -- COMMIT below; capture it up front because the heartbeat UPDATE later
    -- in this procedure assigns an XID itself. When it is false the caller
    -- is driving us inside an explicit transaction block (e.g. the example
    -- apps), where issuing COMMIT is not allowed, so we skip every COMMIT.
    __had_prior_xact := pg_current_xact_id_if_assigned() IS NOT NULL;

    -- Subscribe to block-arrival notifications so hive.app_wait_for_new_block
    -- can wait on hive.wait_for_new_block instead of polling with pg_sleep
    -- (issue #328). LISTEN is idempotent, so this is a no-op after the
    -- first iteration in a session. The registration becomes effective at
    -- the next COMMIT -- either the gated one below or, for callers that
    -- drive their own transactions, their own COMMIT; until then the wait
    -- falls back to its timeout.
    LISTEN haf_new_block;
    LISTEN haf_new_irreversible;

    -- 1. commit if there is a pending transaction.
    -- This should be the first statement in the procedure. (A second
    -- COMMIT follows the heartbeat UPDATE below, see issue #328.)
    -- Every transaction below that touches hafd.contexts first enters the
    -- compaction gate, see hive.contexts_compaction_gate_key.
    IF __had_prior_xact THEN
        COMMIT;
        PERFORM hive.app_enter_contexts_gate();
        PERFORM hive.app_perform_maintenance( _contexts );
    ELSE
        PERFORM hive.app_enter_contexts_gate();
    END IF;

    SELECT last_active_at INTO __previous_active_at_time
    FROM hafd.contexts  WHERE name = __lead_context_name;

    PERFORM hive.app_check_contexts_synchronized( _contexts );
    _blocks_range := NULL;

    UPDATE hafd.contexts ctx
    SET last_active_at = __now
    WHERE ctx.name = ANY(_contexts);
    PERFORM hive.register_pending_custom_json_type_indexes( _contexts );
    -- Commit the heartbeat immediately so this write transaction is not
    -- held open across the rest of the iteration during live
    -- sync, which would pin the global snapshot horizon and throttle
    -- HOT-prune / autovacuum (issue #328). Only when we are allowed to
    -- COMMIT here (see __had_prior_xact); otherwise the heartbeat is
    -- committed by the caller's own transaction control.
    IF __had_prior_xact THEN
        COMMIT;
        PERFORM hive.app_enter_contexts_gate();
    END IF;

    IF _limit IS NOT NULL
    THEN
        IF hive.app_get_current_block_num( __lead_context_name ) >= _limit THEN
            RETURN;
        END IF;
    END IF;

    -- Each wait below runs after a COMMIT when the procedure may commit, so it
    -- holds no lock on hafd.contexts nor the compaction gate. What this
    -- iteration wrote before deciding to wait is what the caller would have
    -- committed after the procedure returned, only committed earlier; that
    -- includes the events_id move the __skip_attach lock protects below, which
    -- hived's events cleanup sees once committed. The XID taken after the wait
    -- keeps __had_prior_xact true for the next call of an eternal loop.
    IF hive.app_is_paused( _contexts ) THEN
        IF _wait THEN
            IF __had_prior_xact THEN
                COMMIT;
            END IF;
            PERFORM pg_sleep( 1 );
            IF __had_prior_xact THEN
                PERFORM pg_current_xact_id();
            END IF;
        END IF;
        RETURN;
    END IF;

    IF NOT hive.is_instance_ready_for_contexts( _contexts ) THEN
        PERFORM hive.set_waiting_for_haf_stage( _contexts );
        IF _wait THEN
            IF __had_prior_xact THEN
                COMMIT;
            END IF;
            PERFORM pg_sleep( 0.5 );
            IF __had_prior_xact THEN
                PERFORM pg_current_xact_id();
            END IF;
        END IF;
        RETURN;
    END IF;

    ASSERT _override_max_batch IS NULL OR _override_max_batch > 0, 'Custom size of  blocks range is less than 1';

    -- dependency gating: never deliver a block a dependency has not committed, nor one the operation stage holds back
    __block_limit := hive.app_block_limit( _contexts );

    -- A context without stages would never leave wait_for_haf: every iteration would attach it,
    -- process one block and detach it again. Give it the default stages once, persistently.
    IF EXISTS( SELECT 1 FROM hafd.contexts hc WHERE hc.name = ANY(_contexts) AND hc.stages IS NULL )
    THEN
        PERFORM hive.app_context_set_default_stages( _contexts );
    END IF;

    SELECT (hc.loop).* INTO __lead_context_state
    FROM hafd.contexts hc WHERE hc.name = __lead_context_name;

    -- The alarm measures the time since the previous call, i.e. the previous
    -- range's processing plus whatever the caller did in between. Loops that wait
    -- for blocks inside the database (_wait) return here immediately, so that is
    -- processing time; a driver that idles on its own connection between blocks
    -- (_wait => FALSE) would trip it at every block interval, and measures the
    -- processing time of each range itself instead.
    IF _wait AND __lead_context_state IS NOT NULL
      AND ( __now - __previous_active_at_time ) >= (__lead_context_state).current_stage.processing_alarm_threshold
    THEN
        -- only lead context is reported
        PERFORM hive.log_context( __lead_context_name, 'SLOW_PROCESSING'::hafd.context_event );
    END IF;

    -- 2. find current stage if:
    IF hive.is_stages_analyze_required( __lead_context_state, hive.get_estimated_hive_head_block() )
    THEN
        -- get lock to synchronize with potentially running autodetach
        PERFORM  1 FROM hafd.contexts c WHERE c.name = ANY(_contexts) FOR UPDATE;
        SELECT hive.get_sync_state() INTO __hive_sync_state;
        -- Early contexts (hive.app_context_set_early_block_processing) are not attached while hived
        -- replays: there are no reversible blocks yet, and an iteration that finds no block to
        -- process would leave them attached, with shadow-table triggers and union views, for as
        -- long as they wait for hived. hive.app_next_block takes the non-forking path for them.
        -- A forking context that the previous analysis left in a massive stage, and that is still
        -- behind the irreversible head, is not attached here either: hive.app_next_block gives it
        -- only irreversible blocks while detached, and hive.update_attachment attaches it after the
        -- analysis if that selects live. Attaching it here, only for hive.update_attachment to
        -- detach it again, recreated its views and shadow-table triggers at every batch boundary.
        -- The attach is still needed before hive.app_next_block for a context in the live stage
        -- (reversible blocks and fork events are delivered only to attached contexts), one that has
        -- caught up with the irreversible head (its next block is reversible), one never analyzed
        -- (a context created detached has events_id 0, so hive.squash_events does not advance its
        -- irreversible block) and a non-forking one.
        __skip_attach := hive.app_are_forking( _contexts )
            AND COALESCE( (__lead_context_state).current_stage != hafd.live_stage()
                          AND (__lead_context_state).current_stage != hafd.wait_for_haf_stage(), FALSE )
            AND hive.app_get_current_block_num( __lead_context_name ) < COALESCE( hive.get_irreversible_head_block(), 0 );
        IF NOT hive.app_context_are_attached( _contexts ) AND ( __hive_sync_state = 'LIVE' OR NOT hive.is_pruning_enabled() )
           AND hive.is_instance_ready()
        THEN
            IF __skip_attach THEN
                -- The lock hive.app_context_attach would take, held until this iteration commits.
                -- hive.app_next_block moves the context's events_id from hive.unreachable_event_id()
                -- (set by the detach) to the event of the irreversible head, which hived's events
                -- cleanup does not see until we commit: without the lock hived removes that event
                -- in the meantime and one side violates fk_hive_app_context. hived skips the
                -- cleanup while it cannot lock hafd.contexts_attachment, and we wait here for a
                -- cleanup already in progress to commit.
                LOCK TABLE hafd.contexts_attachment IN ROW SHARE MODE;
            ELSE
                PERFORM hive.app_context_attach( _contexts );
            END IF;
        END IF;

        -- pruning makes a problem here:
        -- HAF is synchronizing only a small batch of blocks in ahead of ctx cb
        -- but at the beginning there is no sense to switch stages when
        -- there is a lot of block to the hive blockchain head (not to the head on our instance)
        -- app next block return range of irreversible blocks which are already synced
        -- but sync is in progress in sqlserializer and we may got millions of blocks
        -- here is no sense to switch the contexts
        -- The blocks come from hive.app_next_block, not from the functions behind it:
        -- CI setups wrap it to shape the ranges an application is given (hivemind's
        -- mocks cap the massive sync below its live tail). Its wait is deferred to
        -- after the COMMIT below.
        PERFORM hive.app_begin_deferred_wait();
        SELECT * FROM hive.app_next_block( _contexts, _wait, __block_limit ) INTO _blocks_range;
        IF hive.app_end_deferred_wait()
        THEN
            -- no block yet: a row of NULLs, not NULL, as when hive.app_next_block returned
            -- NULL into it; clients reading the OUT value expect (,)
            _blocks_range := ROW( NULL, NULL )::hive.blocks_range;
            PERFORM hive.update_stages_at_head( _contexts, __hive_sync_state );
            IF _wait THEN
                IF __had_prior_xact THEN
                    COMMIT;
                END IF;
                PERFORM hive.app_wait_for_new_block( __block_limit );
                IF __had_prior_xact THEN
                    PERFORM pg_current_xact_id();
                END IF;
            END IF;
            RETURN;
        END IF;
        IF _blocks_range IS NULL
        THEN
            PERFORM hive.update_stages_at_head( _contexts, __hive_sync_state );
            RETURN;
        END IF;

        -- all context now got computed their stages
        PERFORM hive.analyze_stages( _contexts, _blocks_range,hive.get_estimated_hive_head_block() );
        SELECT (hc.loop).* INTO __lead_context_state
        FROM hafd.contexts hc WHERE hc.name = __lead_context_name;

        _blocks_range.last_block := LEAST(
              _blocks_range.last_block
            , COALESCE(
                    _blocks_range.first_block + _override_max_batch - 1
                , _blocks_range.first_block + __lead_context_state.size_of_blocks_batch - 1
              )
            , COALESCE( _limit, __lead_context_state.end_block_range)
            , __lead_context_state.end_block_range
            , __block_limit
        );
    ELSE
        -- we continue iterating blocks in range
        IF hive.get_irreversible_head_block() < __lead_context_state.current_batch_end + 1
        THEN
            -- there may be a situation when there are no irreversible blocks dumped yest
            -- because stage analyze is based on real hive blockchain head block, not on blocks already synced by the hived
            RETURN;
        END IF;

        _blocks_range.first_block = __lead_context_state.current_batch_end + 1;

        IF _blocks_range.first_block > __block_limit THEN
            -- a dependency has not committed the next block yet
            _blocks_range := NULL;
            IF _wait THEN
                IF __had_prior_xact THEN
                    COMMIT;
                END IF;
                PERFORM pg_sleep( 0.25 );
                IF __had_prior_xact THEN
                    PERFORM pg_current_xact_id();
                END IF;
            END IF;
            RETURN;
        END IF;

        _blocks_range.last_block := LEAST(
              COALESCE(
                    _blocks_range.first_block + _override_max_batch - 1
                  , _blocks_range.first_block + __lead_context_state.size_of_blocks_batch - 1
              )
            , COALESCE( _limit, __lead_context_state.end_block_range)
            , __lead_context_state.end_block_range
            , hive.get_irreversible_head_block()
            , __block_limit
        );
    END IF;

    UPDATE hafd.contexts ctx
    SET
          loop.current_batch_end = _blocks_range.last_block
        , loop.end_block_range = __lead_context_state.end_block_range
    WHERE ctx.name=ANY(_contexts);

    PERFORM hive.update_attachment( _contexts );

    UPDATE hafd.contexts ctx
    SET current_block_num = _blocks_range.last_block
    WHERE ctx.name = ANY(_contexts);
END;
$body$;

CREATE OR REPLACE PROCEDURE hive.app_next_iteration( _context hafd.context_name, _blocks_range OUT hive.blocks_range, _override_max_batch INTEGER = NULL, _limit INTEGER = NULL, _wait BOOLEAN = TRUE )
    LANGUAGE 'plpgsql'
AS
$body$
BEGIN
    CALL hive.app_next_iteration( ARRAY[ _context ], _blocks_range, _override_max_batch, _limit, _wait );
END;
$body$;
