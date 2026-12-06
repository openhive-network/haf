CREATE OR REPLACE FUNCTION hive.app_create_views_for_contexts( _name hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.create_context_data_view( _name );
    PERFORM hive.create_blocks_view( _name );
    PERFORM hive.create_transactions_view( _name );
    PERFORM hive.create_operations_view( _name );
    PERFORM hive.create_operations_view_extended( _name );
    PERFORM hive.create_signatures_view( _name );
    PERFORM hive.create_accounts_view( _name );
    PERFORM hive.create_account_operations_view( _name );
    PERFORM hive.create_applied_hardforks_view( _name );
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.app_create_context(
      _name hafd.context_name
    , _schema TEXT
    , _is_forking BOOLEAN = TRUE
    , _is_attached BOOLEAN = TRUE
)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF _is_forking AND hive.is_lite_mode() THEN
        RAISE WARNING 'Lite mode active: forcing _is_forking=FALSE for context "%"', _name;
        _is_forking := FALSE;
    END IF;

    -- Any context always starts with block before genesis, the app may detach the context and execute 'massive sync'
    -- after massive sync the application must attach its context to last already synced block
    PERFORM hive.context_create(
          _name
        , _schema
        , ( CASE WHEN hive.is_lite_schema() THEN NULL ELSE ( SELECT MAX( hf.id ) FROM hafd.fork hf ) END ) -- current fork id
        , COALESCE( ( SELECT hid.consistent_block FROM hafd.hive_state hid ), 0 ) -- head of irreversible block
        , _is_forking
        , _is_attached
        , NULL
    );

    PERFORM hive.app_create_views_for_contexts( _name );
    PERFORM hive.log_context( _name, 'CREATED'::hafd.context_event );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_create_context(
      _name hafd.context_name
    , _schema TEXT
    , _stages hafd.application_stages
    , _is_forking BOOLEAN = TRUE
)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    IF _is_forking AND hive.is_lite_mode() THEN
        RAISE WARNING 'Lite mode active: forcing _is_forking=FALSE for context "%"', _name;
        _is_forking := FALSE;
    END IF;

    -- Any context always starts with block before genesis, the app may detach the context and execute 'massive sync'
    -- after massive sync the application must attach its context to last already synced block
    PERFORM hive.context_create(
            _name
        , _schema
        , ( CASE WHEN hive.is_lite_schema() THEN NULL ELSE ( SELECT MAX( hf.id ) FROM hafd.fork hf ) END ) -- current fork id
        , COALESCE( ( SELECT hid.consistent_block FROM hafd.hive_state hid ), 0 ) -- head of irreversible block
        , _is_forking
        , False
        , _stages
    );

    PERFORM hive.app_create_views_for_contexts( _name );
    PERFORM hive.log_context( _name, 'CREATED'::hafd.context_event );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_remove_context( _name hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_state_provider_drop_all( _name );

    PERFORM hive.drop_applied_hardforks_view( _name );
    PERFORM hive.drop_signatures_view( _name );
    PERFORM hive.drop_operations_view( _name );
    PERFORM hive.drop_operations_view_extended( _name );
    PERFORM hive.drop_transactions_view( _name );
    PERFORM hive.drop_blocks_view( _name );
    PERFORM hive.drop_accounts_view( _name );
    PERFORM hive.drop_account_operations_view( _name );
    PERFORM hive.drop_context_data_view( _name );
    PERFORM hive.app_remove_index_dependencies( _name );
    PERFORM hive.context_remove( _name );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_reset_data( _name hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
  IF hive.app_context_exists( _name ) THEN
    PERFORM hive.app_remove_context(_name);
  END IF;

  EXECUTE format( 'DROP SCHEMA IF EXISTS %s CASCADE;', _name );
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.app_context_exists( _name TEXT )
    RETURNS BOOL
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN hive.context_exists( _name );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_are_forking( _context_names hive.contexts_group )
    RETURNS BOOL
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result TEXT[];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _context_names );

    -- In lite schema mode, forking is never possible (is_forking column doesn't exist)
    IF hive.is_lite_schema() THEN
        RETURN FALSE;
    END IF;

    SELECT ARRAY_AGG( hc.name ) INTO __result
    FROM hafd.contexts hc
    WHERE hc.name::TEXT = ANY( _context_names ) AND hc.is_forking = TRUE;

    IF array_length( __result, 1 ) IS NULL THEN
        RETURN FALSE;
    END IF;

    IF array_length( __result, 1 ) = 0 THEN
        RETURN FALSE;
    END IF;

    IF array_length( __result, 1 ) != array_length( _context_names, 1 ) THEN
        RAISE EXCEPTION  'Group  %  consists forking and non forking contexts, and only % are forking.', _context_names, __result;
    END IF;

    RETURN TRUE;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_is_forking( _context_name hafd.context_name )
    RETURNS BOOL
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result BOOL;
BEGIN
    -- if there there is a registered table for a given context
    SELECT  * FROM hive.app_are_forking( ARRAY[ _context_name ] ) INTO __result;
    RETURN __result;
END;
$BODY$
;

-- _wait: when FALSE, return NULL immediately instead of waiting inside the
--        database for the next block (for drivers that idle on their own
--        connection, see Readme: block processing drivers).
-- _block_limit: highest block that may be delivered; NULL computes it from the
--        application registry and the operation stage (hive.app_block_limit).
-- Paused applications (hive.app_pause) get NULL.
-- The wait runs inside the caller's transaction; hive.app_next_iteration, which
-- gets its blocks from this function, defers it and commits before it waits
-- instead (hive.app_begin_deferred_wait). Holds hived's compaction of
-- hafd.contexts back until the caller's transaction ends
-- (hive.app_enter_contexts_gate).
CREATE OR REPLACE FUNCTION hive.app_next_block( _context_names hive.contexts_group, _wait BOOLEAN = TRUE, _block_limit INT = NULL )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __block_limit INT;
    __result hive.blocks_range;
BEGIN
    PERFORM hive.app_enter_contexts_gate();
    __block_limit := COALESCE( _block_limit, hive.app_block_limit( _context_names ) );
    __result := hive.app_find_next_block( _context_names, _wait, __block_limit );

    IF __result.first_block > __result.last_block THEN
        IF _wait AND NOT hive.app_defer_wait_for_new_block() THEN
            PERFORM hive.app_wait_for_new_block( __block_limit );
        END IF;
        RETURN NULL;
    END IF;

    RETURN __result;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_next_block( _context_name hafd.context_name )
    RETURNS hive.blocks_range
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
   RETURN hive.app_next_block( ARRAY[ _context_name ] );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_attach( _contexts hive.contexts_group )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __head_of_irreversible_block hafd.blocks.num%TYPE:=0;
    __current_block_num INT;
    __fork_id hafd.fork.id%TYPE := 1;
    __lead_context hafd.context_name := _contexts[1];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    -- lock EXCLUSIVE may be taken by hived in function:
    -- hive.set_irreversible
    -- so here we can stuck while hived is servicing a new irreversible block notification
    LOCK TABLE hafd.contexts_attachment IN ROW SHARE MODE;

    SELECT hc.current_block_num INTO __current_block_num
    FROM hafd.contexts hc
    WHERE hc.name = __lead_context;

    SELECT hir.consistent_block INTO __head_of_irreversible_block
    FROM hafd.hive_state hir;

    IF __current_block_num > __head_of_irreversible_block THEN
        RAISE EXCEPTION 'Cannot attach context % because the block num % is grater than top of irreversible block %'
            , _contexts, __current_block_num,  __head_of_irreversible_block;
    END IF;

    SELECT MAX(hf.id) INTO __fork_id FROM hafd.fork hf WHERE hf.block_num <= GREATEST(__current_block_num, 1);

    UPDATE hafd.contexts
    SET   fork_id = __fork_id
      , irreversible_block = COALESCE( __head_of_irreversible_block, 0 )
      , events_id = 0 -- during app_next_block correct event will be found
      , last_active_at = NOW()
    WHERE name =ANY( _contexts )
    ;

    -- re-create view which mixes irreversible and reversible data
    PERFORM
          hive.context_attach( context.*, __current_block_num )
        , hive.create_blocks_view(  context.* )
        , hive.create_transactions_view(  context.* )
        , hive.create_operations_view(  context.* )
        , hive.create_operations_view_extended(  context.* )
        , hive.create_signatures_view(  context.* )
        , hive.create_accounts_view(  context.* )
        , hive.create_account_operations_view(  context.* )
        , hive.create_applied_hardforks_view(  context.* )
    FROM unnest( _contexts ) as context;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_attach( _context hafd.context_name )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_context_attach( ARRAY[ _context ] );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE hive.appproc_context_attach( _contexts hive.contexts_group )
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.app_context_attach( _contexts );
    COMMIT;
END;
$BODY$
;


CREATE OR REPLACE PROCEDURE hive.appproc_context_attach( IN _context hafd.context_name )
    LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CALL hive.appproc_context_attach( ARRAY[ _context ] );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_detach( _contexts hive.contexts_group )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    PERFORM
          hive.context_detach( context.* )
        , hive.create_all_irreversible_blocks_view( context.* )
        , hive.create_all_irreversible_transactions_view( context.* )
        , hive.create_all_irreversible_operations_view( context.* )
        , hive.create_all_irreversible_operations_view_extended( context.* )
        , hive.create_all_irreversible_signatures_view( context.* )
        , hive.create_all_irreversible_accounts_view( context.* )
        , hive.create_all_irreversible_account_operations_view( context.* )
        , hive.create_all_irreversible_applied_hardforks_view( context.* )
    FROM unnest( _contexts ) as context;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_detach(  _context hafd.context_name )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_context_detach( ARRAY[ _context ] );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_set_non_forking( _contexts hive.contexts_group  )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    -- Idempotent: skip if all contexts are already non-forking
    IF NOT EXISTS (SELECT 1 FROM hafd.contexts WHERE name = ANY(_contexts) AND is_forking) THEN
        RETURN;
    END IF;

    PERFORM hive.app_check_contexts_synchronized( _contexts );

    -- detaching is the best method to remove reversible data and triggers
    PERFORM
          hive.context_detach( context.* )
    FROM unnest( _contexts ) as context;

    UPDATE hafd.contexts hc
    SET is_forking = false
      , last_active_at = NOW()
    WHERE hc.name = ANY( _contexts );

    -- we are reattaching the contexts but the triggers won't be recreated
    -- because now the contexts are non-forking
    -- reattach at the context's own position (after detach, which for forking
    -- contexts has already rewound it to the irreversible block) - anchoring at
    -- hc.irreversible_block skipped or re-delivered blocks (issue #334)
    PERFORM
        hive.context_attach( context.text, hc.current_block_num )
    FROM hafd.contexts hc
    JOIN unnest( _contexts ) as context ON context.text = hc.name;

    PERFORM hive.drop_rowid_index( hrt.origin_table_schema, hrt.origin_table_name )
    FROM hafd.registered_tables hrt
    JOIN hafd.contexts hc ON hrt.context_id = hc.id
    JOIN unnest( _contexts ) as context ON context.text = hc.name;
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.app_context_set_non_forking( _context hafd.context_name )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_context_set_non_forking( ARRAY[ _context ] );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_context_set_forking( _contexts hive.contexts_group  )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    IF hive.is_lite_mode() THEN
        RAISE EXCEPTION 'Cannot set forking mode in lite mode. Lite mode only supports non-forking contexts.';
    END IF;

    -- Idempotent: skip if all contexts are already forking
    IF NOT EXISTS (SELECT 1 FROM hafd.contexts WHERE name = ANY(_contexts) AND NOT is_forking) THEN
        RETURN;
    END IF;

    PERFORM hive.app_check_contexts_synchronized( _contexts );

    -- detaching is the best method to remove reversible data and triggers
    PERFORM
        hive.context_detach( context.* )
    FROM unnest( _contexts ) as context;

    UPDATE hafd.contexts hc
    SET is_forking = true
      , last_active_at = NOW()
    WHERE hc.name = ANY( _contexts );
    --recursive
    -- to recreate triggers
    -- reattach at the context's own position - anchoring at hc.irreversible_block
    -- teleported the context past blocks not yet processed by the application,
    -- which were then never delivered to it (issue #334)
    PERFORM
        hive.context_attach( context.text, hc.current_block_num )
    FROM hafd.contexts hc
    JOIN unnest( _contexts ) as context ON context.text = hc.name;

    PERFORM hive.create_rowid_index( hrt.origin_table_schema, hrt.origin_table_name )
    FROM hafd.registered_tables hrt
    JOIN hafd.contexts hc ON hrt.context_id = hc.id
    JOIN unnest( _contexts ) as context ON context.text = hc.name;

END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.app_context_set_forking( _context hafd.context_name )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_context_set_forking( ARRAY[ _context ] );
END;
$BODY$
;

--- Builds the hive_rowid index of a table registered in the context, which hive.app_context_set_forking
--- otherwise builds inside the caller's transaction; idempotent (see hive.create_rowid_index).
--- Only a role that may act as the context's owner can call it.
CREATE OR REPLACE FUNCTION hive.app_create_rowid_index( _context hafd.context_name, _table_schema TEXT, _table_name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __owner NAME;
BEGIN
    IF hive.is_lite_schema() THEN
        RAISE EXCEPTION 'Registered tables have no hive_rowid column in the lite schema';
    END IF;

    SELECT hc.owner INTO __owner FROM hafd.contexts hc WHERE hc.name = _context;
    IF __owner IS NULL THEN
        RAISE EXCEPTION 'Context % does not exist', _context;
    END IF;
    IF NOT hive.can_impersonate( current_user, __owner ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot build its rowid indexes', current_user, _context;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM hafd.registered_tables hrt
        JOIN hafd.contexts hc ON hc.id = hrt.context_id
        WHERE hc.name = _context
          AND hrt.origin_table_schema = lower( _table_schema )
          AND hrt.origin_table_name = lower( _table_name )
    ) THEN
        RAISE EXCEPTION 'Table %.% is not registered in context %', _table_schema, _table_name, _context;
    END IF;

    PERFORM hive.create_rowid_index( _table_schema, _table_name );
END
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_register_table( _table_schema TEXT,  _table_name TEXT,  _context TEXT )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
DECLARE
    __schema VARCHAR;
BEGIN
    SELECT schema INTO __schema
    FROM hafd.contexts hc
    WHERE hc.name = _context;
    IF NOT hive.is_lite_schema() THEN
        IF NOT EXISTS (
            SELECT 1 FROM information_schema.columns
            WHERE table_schema = _table_schema AND table_name = _table_name AND column_name = 'hive_rowid'
        ) THEN
            EXECUTE format( 'ALTER TABLE %I.%s ADD COLUMN hive_rowid BIGINT NOT NULL DEFAULT 0', _table_schema, _table_name );
        END IF;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_inherits
        WHERE inhrelid = format('%I.%I', _table_schema, _table_name)::regclass
          AND inhparent = format('%I.%I', __schema, _context)::regclass
    ) THEN
        EXECUTE format( 'ALTER TABLE %I.%s INHERIT %I.%s', _table_schema, _table_name, __schema, _context );
    END IF;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_unregister_table( _table_schema TEXT,  _table_name TEXT )
    RETURNS void
    LANGUAGE 'plpgsql'
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.unregister_table( _table_schema, _table_name );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_get_irreversible_block()
    RETURNS hafd.contexts.irreversible_block%TYPE
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result hafd.contexts.irreversible_block%TYPE;
BEGIN
    __result := COALESCE( ( SELECT consistent_block FROM hafd.hive_state ), 0 );
    RETURN __result;
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_get_irreversible_block( _context_name hafd.context_name )
    RETURNS hafd.contexts.irreversible_block%TYPE
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result hafd.contexts.irreversible_block%TYPE;
BEGIN
    IF hive.app_is_forking( _context_name )
    THEN
        SELECT hc.irreversible_block INTO __result
        FROM hafd.contexts hc
        WHERE hc.name = _context_name;
    ELSE
        __result := COALESCE((SELECT hb.num from hafd.blocks hb ORDER BY num DESC LIMIT 1), 0);
    END IF;

    RETURN __result;
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_context_are_attached( _contexts hive.contexts_group )
    RETURNS bool
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result bool[];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    SELECT ARRAY_AGG( DISTINCT(hca.is_attached) )  is_attached INTO __result
    FROM hafd.contexts_attachment hca
    JOIN hafd.contexts hc ON hc.id = hca.context_id
    WHERE hc.name =ANY( _contexts );

    IF __result IS NULL OR ARRAY_LENGTH( __result, 1 ) != 1 THEN
        RAISE EXCEPTION 'No contexts or attached and detached contexts are present in the same group %', _contexts;
    END IF;

    RETURN __result[ 1 ];
END;
$BODY$;


CREATE OR REPLACE FUNCTION hive.app_context_is_attached( _context hafd.context_name )
    RETURNS bool
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN hive.app_context_are_attached( ARRAY[ _context ] );
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_update_last_active_at( _contexts hive.contexts_group )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __contexts_id INTEGER[];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    SELECT ARRAY_AGG(id) INTO __contexts_id
    FROM hafd.contexts
    WHERE name = ANY( _contexts );

    IF __contexts_id IS NULL THEN
        RAISE EXCEPTION 'Contexts do not exist';
    END IF;

    UPDATE hafd.contexts SET last_active_at = NOW()
    WHERE id =ANY( __contexts_id );
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_update_last_active_at( _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_update_last_active_at( ARRAY[ _context ]);
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_set_current_block_num( _contexts hive.contexts_group, _block_num INTEGER )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __contexts_id INTEGER[];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    SELECT ARRAY_AGG(id) INTO __contexts_id
    FROM hafd.contexts hc
    JOIN hafd.contexts_attachment hca ON hca.context_id = hc.id
    WHERE name = ANY( _contexts ) AND hca.is_attached = FALSE;

    IF __contexts_id IS NULL THEN
        RAISE EXCEPTION 'Contexts do not exist';
    END IF;
    IF ARRAY_LENGTH( __contexts_id, 1 ) != ARRAY_LENGTH( _contexts, 1 ) THEN
        RAISE EXCEPTION 'Cannot directly set current_block_num when contexts are attached';
    END IF;

    UPDATE hafd.contexts SET current_block_num = _block_num, last_active_at = NOW()
    WHERE id =ANY( __contexts_id );
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_set_current_block_num( _context hafd.context_name, _block_num INTEGER )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_set_current_block_num( ARRAY[ _context ], _block_num );
END;
$BODY$;


CREATE OR REPLACE FUNCTION hive.app_get_current_block_num( _contexts hive.contexts_group )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result INTEGER[];
BEGIN
    PERFORM hive.app_check_contexts_synchronized( _contexts );

    SELECT ARRAY_AGG( current_block_num ) current_block_num INTO __result
    FROM hafd.contexts
    WHERE name =ANY( _contexts );

    IF __result IS NULL THEN
        RAISE EXCEPTION 'Contexts do not exist';
    END IF;

    SELECT ARRAY_AGG( DISTINCT( blocks.* ) ) INTO __result
    FROM UNNEST( __result ) as blocks;

    IF ARRAY_LENGTH( __result, 1 ) != 1 THEN
        RAISE EXCEPTION 'Inconsistent block num in context group %', _contexts;
    END IF;

    RETURN __result[ 1 ];
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_get_current_block_num( _context_name hafd.context_name )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN hive.app_get_current_block_num( ARRAY[ _context_name ] );
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.grant_select_for_state_providers_table( _table_name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    -- TODO(mickiewicz@syncad.com) Here is a problem with schema hafd
    -- not returned by the any of already implemented state_providers
    -- need to investigate why schema is not a part of table name
    -- in the template there is a note that hive. must be returned for each state provider table name
    EXECUTE format( 'GRANT SELECT ON TABLE hafd.%s TO hive_applications_group', _table_name );
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_state_provider_import( _state_provider hafd.state_providers, _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __context_id hafd.contexts.id%TYPE;
BEGIN
    -- the enum keeps 'KEYAUTH' because PostgreSQL cannot drop an enum value
    IF _state_provider = 'KEYAUTH' THEN
        RAISE EXCEPTION 'The KEYAUTH state provider was removed from HAF; use the l2_framework HAF application (https://gitlab.syncad.com/hive/l2_framework), which keeps block-versioned authority tables, instead';
    END IF;

    SELECT hac.id, hive.check_owner( hac.name, hac.owner )
    FROM hafd.contexts hac
    WHERE hac.name = _context
    INTO __context_id;

    __context_id = hive.get_context_id( _context );

    IF EXISTS( SELECT 1 FROM hafd.state_providers_registered WHERE context_id = __context_id AND state_provider = _state_provider ) THEN
        RAISE LOG 'The state % provider is already imported for context %.', _state_provider, _context;
        RETURN;
    END IF;


    EXECUTE format(
        'INSERT INTO hafd.state_providers_registered( context_id, state_provider, tables, owner )
        SELECT %s , %L, hive.start_provider_%s( %L ), current_user
        ON CONFLICT DO NOTHING', __context_id, _state_provider, _state_provider, _context
    );

    EXECUTE format(
            'SELECT hive.runtimecode_provider_%s( %L )', _state_provider, _context
    );

    PERFORM
        hive.grant_select_for_state_providers_table( unnest( hsp.tables ) )
    FROM hafd.state_providers_registered hsp
    WHERE hsp.context_id = __context_id AND hsp.state_provider = _state_provider;

    IF NOT hive.app_is_forking( _context ) THEN
        RETURN;
    END IF;

    -- register tables
    PERFORM
          hive.app_register_table( 'hafd', unnest( hsp.tables ), _context )
    FROM hafd.state_providers_registered hsp
    WHERE hsp.context_id = __context_id AND hsp.state_provider = _state_provider;

END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.app_state_providers_update( _first_block hafd.blocks.num%TYPE, _last_block hafd.blocks.num%TYPE, _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __context_id hafd.contexts.id%TYPE;
    __is_attached BOOL;
    __current_block_num hafd.blocks.num%TYPE;
BEGIN
    SELECT hac.id, hca.is_attached, hac.current_block_num
    FROM hafd.contexts hac
    JOIN hafd.contexts_attachment hca ON hac.id = hca.context_id
    WHERE hac.name = _context
        INTO __context_id, __is_attached, __current_block_num;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'No context with name %', _context;
    END IF;

    IF __is_attached = TRUE AND _first_block != _last_block  THEN
        RAISE EXCEPTION 'Only one block can be processed when context is attached';
    END IF;

    IF _first_block > _last_block THEN
        RAISE EXCEPTION 'First block % is greater than %', _first_block, _last_block;
    END IF;

    PERFORM hive.update_one_state_providers( _first_block, _last_block, hsp.state_provider, _context )
    FROM hafd.state_providers_registered hsp
    WHERE hsp.context_id = __context_id;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_state_provider_drop( _state_provider hafd.state_providers, _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    EXECUTE format(
            'SELECT hive.drop_state_provider_%s( %L )'
        , _state_provider, _context
        );

    DELETE FROM hafd.state_providers_registered hsp
        USING hafd.contexts hc
    WHERE hc.name = _context AND hsp.state_provider = _state_provider AND hc.id = hsp.context_id;

    UPDATE hafd.contexts
    SET last_active_at = NOW()
    WHERE name = _context;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_state_provider_drop_all( _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_state_provider_drop( hsp.state_provider, _context )
    FROM hafd.state_providers_registered hsp
    JOIN hafd.contexts hc ON hc.id = hsp.context_id
    WHERE hc.name = _context;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_wait_for_ready_instance(IN _context_name hafd.context_name, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
  RETURNS VOID
  LANGUAGE plpgsql
  VOLATILE
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_ready_instance(ARRAY[_context_name], _timeout, _wait_time);
END
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_wait_for_ready_instance(IN _contexts hive.contexts_group, IN _timeout INTERVAL DEFAULT '5 min'::INTERVAL, IN _wait_time INTERVAL DEFAULT '500 ms'::INTERVAL)
  RETURNS VOID
  LANGUAGE plpgsql
  VOLATILE
AS
$BODY$
BEGIN
  PERFORM hive.wait_for_ready_instance(_contexts, _timeout, _wait_time);
END
$BODY$;

--- _enabled TRUE lets hive.app_next_iteration and hive.app_next_block deliver irreversible blocks to the contexts
--- as soon as hive.is_instance_ready_for_block_processing() holds, instead of hive.is_instance_ready(): during a
--- massive sync of hived run with psql-massive-index-policy=keep-monotonic the contexts then process blocks
--- while hived still replays and the deferred core indexes are missing. Only for applications whose block
--- processing does not need those indexes; wait for one with hive.wait_for_core_indexes before a step that does.
--- A group delivers blocks early only when all its contexts are enabled.
CREATE OR REPLACE FUNCTION hive.app_context_set_early_block_processing( _contexts hive.contexts_group, _enabled BOOLEAN DEFAULT TRUE )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __updated INTEGER;
BEGIN
    UPDATE hafd.contexts
    SET early_block_processing = _enabled
    WHERE name = ANY( _contexts );
    GET DIAGNOSTICS __updated = ROW_COUNT;

    IF __updated != ( SELECT COUNT( DISTINCT c ) FROM unnest( _contexts ) AS c ) THEN
        RAISE EXCEPTION 'Some contexts from group % do not exist', _contexts;
    END IF;
END
$BODY$;

--- _finalizing TRUE tells hived that the contexts are finalizing their sync (e.g. building their own indexes
--- after a massive sync). While a context, attached or detached, is finalizing, hived starts no CREATE INDEX CONCURRENTLY
--- of an index registered with hive.register_index_dependency less than psql-index-build-max-deferral seconds
--- ago, because its scan would hold back vacuum of the whole database. Clear the flag with _finalizing FALSE.
CREATE OR REPLACE FUNCTION hive.app_set_finalizing( _contexts hive.contexts_group, _finalizing BOOLEAN DEFAULT TRUE )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __updated INTEGER;
BEGIN
    UPDATE hafd.contexts
    SET is_finalizing = _finalizing
    WHERE name = ANY( _contexts );
    GET DIAGNOSTICS __updated = ROW_COUNT;

    IF __updated != ( SELECT COUNT( DISTINCT c ) FROM unnest( _contexts ) AS c ) THEN
        RAISE EXCEPTION 'Some contexts from group % do not exist', _contexts;
    END IF;
END
$BODY$;

--- Asks hived not to leave the context behind during a massive sync (replay or P2P sync): while the context is
--- not in its live stage (attached or detached) and trails the head committed by hive.end_massive_sync by more than
--- _max_lead_blocks blocks, hived pauses dumping new blocks, and resumes once the context is within 75% of it.
--- The lead is density-aware: it also allows _max_lead_blocks times hived's psql-massive-sync-pacing-dense-ops-per-block
--- operations, and the context holds a pause only while it trails by more than both.
--- See psql-massive-sync-pacing in src/sql_serializer/README.md. NULL or 0 clears the registration.
--- Only a role that may act as the context's owner can change it.
CREATE OR REPLACE FUNCTION hive.app_set_massive_sync_pacing( _context hafd.context_name, _max_lead_blocks INTEGER )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __owner NAME;
BEGIN
    IF _max_lead_blocks < 0 THEN
        RAISE EXCEPTION 'The maximum lead of context % must not be negative, got %', _context, _max_lead_blocks;
    END IF;

    SELECT hc.owner INTO __owner FROM hafd.contexts hc WHERE hc.name = _context;
    IF __owner IS NULL THEN
        RAISE EXCEPTION 'Context % does not exist', _context;
    END IF;
    IF NOT hive.can_impersonate( current_user, __owner ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot change its massive sync pacing', current_user, _context;
    END IF;

    UPDATE hafd.contexts
    SET massive_sync_max_lead = NULLIF( _max_lead_blocks, 0 )
    WHERE name = _context;
END
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_clear_massive_sync_pacing( _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM hive.app_set_massive_sync_pacing( _context, NULL );
END
$BODY$;

CREATE OR REPLACE FUNCTION hive.app_check_contexts_synchronized( _contexts hive.contexts_group )
    RETURNS VOID
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __number_of_rows INTEGER;
BEGIN
    IF hive.is_lite_schema() THEN
        SELECT COUNT(
            DISTINCT(
                       ctx.current_block_num
                     , hca.is_attached
                     , ctx.events_id
                     , (ctx.loop).size_of_blocks_batch
                     , (ctx.loop).current_batch_end
                     , (ctx.loop).end_block_range
            )
        ) INTO __number_of_rows
        FROM hafd.contexts ctx
        JOIN hafd.contexts_attachment hca ON hca.context_id = ctx.id
        WHERE ctx.name =ANY(_contexts);
    ELSE
        SELECT COUNT(
            DISTINCT(
                       ctx.current_block_num
                     , hca.is_attached
                     , ctx.events_id
                     , ctx.is_forking
                     , (ctx.loop).size_of_blocks_batch
                     , (ctx.loop).current_batch_end
                     , (ctx.loop).end_block_range
            )
        ) INTO __number_of_rows
        FROM hafd.contexts ctx
        JOIN hafd.contexts_attachment hca ON hca.context_id = ctx.id
        WHERE ctx.name =ANY(_contexts);
    END IF;

    IF __number_of_rows != 1 THEN
        RAISE EXCEPTION 'Contexts % are not synchronized', _contexts;
    END IF;
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.is_app_in_sync( _contexts hive.contexts_group  )
    RETURNS BOOLEAN
    LANGUAGE 'plpgsql'
    STABLE
AS
$BODY$
BEGIN
    RETURN COALESCE((SELECT BOOL_AND(hc.id IS NOT NULL AND hca.is_attached AND consistent_block - hc.current_block_num <= 1)
                     FROM UNNEST(_contexts) AS context_names(name)
                     LEFT JOIN hafd.contexts hc USING(name)
                     JOIN hafd.contexts_attachment hca ON hca.context_id = hc.id
                     CROSS JOIN hafd.hive_state), FALSE);
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.is_app_in_sync( _context hafd.context_name )
    RETURNS BOOLEAN
    LANGUAGE 'plpgsql'
    STABLE
AS
$BODY$
BEGIN
    RETURN hive.is_app_in_sync( ARRAY[ _context ] );
END;
$BODY$
;


CREATE OR REPLACE FUNCTION hive.get_app_current_block_age(_contexts hive.contexts_group)
    RETURNS interval
    LANGUAGE 'plpgsql'
    STABLE
AS $BODY$
BEGIN
    RETURN now() - (select min(coalesce(hafd.blocks.created_at, hafd.blocks_reversible.created_at, to_timestamp(0))) from
                    UNNEST(_contexts) AS context_names(name)
                    LEFT JOIN hafd.contexts USING(name)
                    LEFT JOIN hafd.blocks on hafd.blocks.num = hafd.contexts.current_block_num
                    LEFT JOIN hafd.blocks_reversible on hafd.blocks_reversible.num = hafd.contexts.current_block_num AND
                                                        hafd.blocks_reversible.fork_id = hafd.contexts.fork_id
                    );
END;
$BODY$;

CREATE OR REPLACE FUNCTION hive.get_app_current_block_age(_context hive.context_name)
    RETURNS interval
    LANGUAGE 'plpgsql'
    STABLE
AS $BODY$
BEGIN
    RETURN hive.get_app_current_block_age(ARRAY[_context]);
END;
$BODY$;
