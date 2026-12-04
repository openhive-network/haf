-- Application registry API (issue #341). See applications.sql for the model.

-- Registers (or re-registers, keeping the paused flag) an application: a group of
-- contexts owned by the caller, and optionally the procedure a block-processing
-- driver calls with each delivered range. Contexts may belong to one application only.
-- _contexts cannot be empty (hive.contexts_group refuses it): an application without
-- contexts registers with hive.app_register_lock_only.
-- _completed_block_function: for applications whose committed position is not
-- their contexts' current_block_num (e.g. a massive sync that commits the position
-- before the batch's data), '<schema>.<function>' returning INT; see
-- hive.app_dependencies_block_limit.
-- Re-registering clears the health function; set it again with
-- hive.app_set_health_function.
-- Applications probe for this exact signature with to_regprocedure, so it must not
-- gain parameters: set further properties through separate functions.
CREATE OR REPLACE FUNCTION hive.app_register( _name TEXT, _contexts hive.contexts_group, _process_procedure TEXT = NULL, _completed_block_function TEXT = NULL )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __missing TEXT;
    __taken TEXT;
    __taken_by TEXT;
BEGIN
    PERFORM pg_advisory_xact_lock( hashtext('hive_catalog_modification') );

    SELECT c INTO __missing
    FROM unnest( _contexts ) AS c
    WHERE NOT EXISTS ( SELECT 1 FROM hafd.contexts hc WHERE hc.name = c )
    LIMIT 1;
    IF __missing IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot register application %: context % does not exist', _name, __missing;
    END IF;

    IF EXISTS ( SELECT 1 FROM hafd.contexts hc WHERE hc.name = ANY( _contexts ) AND NOT hive.can_impersonate( current_user, hc.owner ) ) THEN
        RAISE EXCEPTION 'Cannot register application %: role % does not own all of its contexts', _name, current_user;
    END IF;

    -- An application embedded in another one (e.g. the balance tracker inside
    -- haf_block_explorer, whose loop drives both contexts) has all of its contexts
    -- registered as part of that application. Its install script re-run on an
    -- installed database must not fail, and must not take the contexts back.
    SELECT a.name INTO __taken_by
    FROM hafd.applications a
    WHERE a.name != _name AND a.contexts @> _contexts::TEXT[];
    IF __taken_by IS NOT NULL THEN
        RAISE NOTICE 'Application % is not registered: its contexts % are part of application %', _name, _contexts, __taken_by;
        RETURN;
    END IF;

    SELECT a.name, c INTO __taken_by, __taken
    FROM hafd.applications a, unnest( _contexts ) AS c
    WHERE a.name != _name AND a.contexts @> ARRAY[ c::TEXT ]
    LIMIT 1;
    IF __taken IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot register application %: context % already belongs to application %', _name, __taken, __taken_by;
    END IF;

    IF _process_procedure IS NOT NULL AND to_regprocedure( _process_procedure || '( hive.blocks_range )' ) IS NULL THEN
        RAISE EXCEPTION 'Cannot register application %: procedure %( hive.blocks_range ) does not exist', _name, _process_procedure;
    END IF;

    IF _completed_block_function IS NOT NULL AND to_regprocedure( _completed_block_function || '()' ) IS NULL THEN
        RAISE EXCEPTION 'Cannot register application %: function %() does not exist', _name, _completed_block_function;
    END IF;

    INSERT INTO hafd.applications( name, contexts, process_procedure, completed_block_function, health_function, owner )
    VALUES ( _name, _contexts::TEXT[], _process_procedure, _completed_block_function, NULL, current_user )
    ON CONFLICT ( name ) DO UPDATE
    SET contexts = EXCLUDED.contexts, process_procedure = EXCLUDED.process_procedure, completed_block_function = EXCLUDED.completed_block_function,
        health_function = NULL;
END;
$BODY$
;

-- Registers (or re-registers, keeping the paused flag) a lock-only application
-- owned by the caller: one without contexts, process procedure or completed block
-- function, such as an API layer over HAF tables. It exists so that the install-lock
-- helpers (app_locks.sql) treat _name as a registered application: an installer
-- skips while the lock is held, and waits then fails while the application is
-- broken as its health function reports. Nothing can depend on it and no driver can
-- run it. Refuses a name registered with contexts. Re-registering clears the health
-- function; set it again with hive.app_set_health_function.
CREATE OR REPLACE FUNCTION hive.app_register_lock_only( _name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __contexts TEXT[];
BEGIN
    PERFORM pg_advisory_xact_lock( hashtext('hive_catalog_modification') );

    SELECT a.contexts INTO __contexts FROM hafd.applications a WHERE a.name = _name;
    IF CARDINALITY( __contexts ) > 0 THEN
        RAISE EXCEPTION 'Cannot register application % as lock-only: it is registered with contexts %', _name, __contexts;
    END IF;

    INSERT INTO hafd.applications( name, contexts, process_procedure, completed_block_function, health_function, owner )
    VALUES ( _name, '{}', NULL, NULL, NULL, current_user )
    ON CONFLICT ( name ) DO UPDATE
    SET health_function = NULL;
END;
$BODY$
;

-- Sets (NULL clears) the health function of a registered application:
-- '<schema>.<function>' returning TEXT, NULL when the installation is healthy,
-- otherwise why it is broken; see hive._app_broken_reason. Requires the same
-- authority as re-registering the application: a role that can impersonate its
-- owner, or one that bypasses row level security.
CREATE OR REPLACE FUNCTION hive.app_set_health_function( _name TEXT, _health_function TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __owner TEXT;
BEGIN
    PERFORM pg_advisory_xact_lock( hashtext('hive_catalog_modification') );

    SELECT a.owner INTO __owner FROM hafd.applications a WHERE a.name = _name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application % is not registered', _name;
    END IF;

    IF NOT hive.can_impersonate( current_user, __owner )
       AND NOT EXISTS ( SELECT 1 FROM pg_roles r WHERE r.rolname = current_user AND ( r.rolsuper OR r.rolbypassrls ) ) THEN
        RAISE EXCEPTION 'Cannot set the health function of application %: it is owned by %, which role % cannot impersonate', _name, __owner, current_user;
    END IF;

    IF _health_function IS NOT NULL AND to_regprocedure( _health_function || '()' ) IS NULL THEN
        RAISE EXCEPTION 'Cannot set the health function of application %: function %() does not exist', _name, _health_function;
    END IF;

    UPDATE hafd.applications SET health_function = _health_function WHERE name = _name;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_unregister( _name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __dependents TEXT;
BEGIN
    PERFORM pg_advisory_xact_lock( hashtext('hive_catalog_modification') );

    SELECT string_agg( d.application, ', ' ) INTO __dependents
    FROM hafd.application_dependencies d WHERE d.depends_on = _name;
    IF __dependents IS NOT NULL THEN
        RAISE WARNING 'Unregistering application %: applications % depended on it and are no longer gated by it', _name, __dependents;
    END IF;

    DELETE FROM hafd.applications WHERE name = _name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application % is not registered', _name;
    END IF;
END;
$BODY$
;

-- Declares that _name must never process a block before _depends_on has processed
-- and committed it. Dependencies form a DAG; cycles are rejected.
CREATE OR REPLACE FUNCTION hive.app_add_dependency( _name TEXT, _depends_on TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    PERFORM pg_advisory_xact_lock( hashtext('hive_catalog_modification') );

    IF NOT EXISTS ( SELECT 1 FROM hafd.applications WHERE name = _name ) THEN
        RAISE EXCEPTION 'Application % is not registered', _name;
    END IF;
    IF NOT EXISTS ( SELECT 1 FROM hafd.applications WHERE name = _depends_on ) THEN
        RAISE EXCEPTION 'Application % is not registered', _depends_on;
    END IF;
    IF _name = _depends_on THEN
        RAISE EXCEPTION 'Application % cannot depend on itself', _name;
    END IF;
    IF EXISTS ( SELECT 1 FROM hafd.applications WHERE name = _depends_on AND CARDINALITY( contexts ) = 0 ) THEN
        RAISE EXCEPTION 'Application % cannot depend on %: it is a lock-only application, which processes no blocks', _name, _depends_on;
    END IF;

    -- adding _name -> _depends_on closes a cycle iff _name is reachable from _depends_on
    IF EXISTS (
        WITH RECURSIVE reach( name ) AS (
            SELECT _depends_on
            UNION
            SELECT d.depends_on FROM hafd.application_dependencies d JOIN reach r ON d.application = r.name
        )
        SELECT 1 FROM reach WHERE name = _name
    ) THEN
        RAISE EXCEPTION 'Cannot make application % depend on %: it would create a dependency cycle', _name, _depends_on;
    END IF;

    INSERT INTO hafd.application_dependencies( application, depends_on )
    VALUES ( _name, _depends_on )
    ON CONFLICT DO NOTHING;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_remove_dependency( _name TEXT, _depends_on TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    DELETE FROM hafd.application_dependencies WHERE application = _name AND depends_on = _depends_on;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application % does not depend on %', _name, _depends_on;
    END IF;
END;
$BODY$
;

-- A paused application receives no block ranges (hive.app_next_iteration returns
-- NULL) until resumed; its loop keeps running and its contexts stay attached.
CREATE OR REPLACE FUNCTION hive.app_pause( _name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    UPDATE hafd.applications SET paused = TRUE WHERE name = _name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application % is not registered', _name;
    END IF;
END;
$BODY$
;

CREATE OR REPLACE FUNCTION hive.app_resume( _name TEXT )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
BEGIN
    UPDATE hafd.applications SET paused = FALSE WHERE name = _name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Application % is not registered', _name;
    END IF;
END;
$BODY$
;

-- TRUE when any registered application containing one of _contexts is paused.
CREATE OR REPLACE FUNCTION hive.app_is_paused( _contexts hive.contexts_group )
    RETURNS BOOL
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT EXISTS (
        SELECT 1 FROM hafd.applications a
        WHERE a.paused AND a.contexts && _contexts::TEXT[]
    );
$BODY$
;

-- Highest block the applications containing _contexts may be given: the lowest
-- committed position among all contexts of all applications they depend on.
-- NULL when there are no dependencies. Direct dependencies suffice: a dependency
-- is itself gated by its own dependencies, so it can never be ahead of them.
--
-- hafd.contexts.current_block_num is updated in the same transaction as the
-- application's work for that block (hive.app_next_iteration commits the previous
-- iteration before advancing it), so other sessions observe it only once that work
-- is committed: a value of N means "N is fully processed and visible".
--
-- A dependency whose loop does not commit its position together with its data
-- registers a completed_block_function instead (e.g. hivemind's massive sync,
-- which commits the position before the batch as a crash-recovery marker); its
-- result is used in place of its contexts' current_block_num.
CREATE OR REPLACE FUNCTION hive.app_dependencies_block_limit( _contexts hive.contexts_group )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __dep RECORD;
    __completed INTEGER;
    __limit INTEGER;
BEGIN
    FOR __dep IN
        SELECT dep.name, dep.contexts, dep.completed_block_function
        FROM hafd.applications a
        JOIN hafd.application_dependencies d ON d.application = a.name
        JOIN hafd.applications dep ON dep.name = d.depends_on
        WHERE a.contexts && _contexts::TEXT[]
    LOOP
        IF __dep.completed_block_function IS NOT NULL THEN
            EXECUTE format( 'SELECT %s()', __dep.completed_block_function ) INTO __completed;
        ELSE
            SELECT MIN( dc.current_block_num ) INTO __completed
            FROM hafd.contexts dc WHERE dc.name = ANY( __dep.contexts );
        END IF;
        __limit := LEAST( __limit, COALESCE( __completed, 0 ) );
    END LOOP;
    RETURN __limit;
END;
$BODY$
;

-- Highest block hive.app_next_iteration and hive.app_next_block give _contexts: the
-- lowest of hive.app_dependencies_block_limit and hive.operation_stage_hold of those
-- of them that consume the operation stage (hive.operation_stage_consumer_contexts).
-- NULL when neither limits them.
CREATE OR REPLACE FUNCTION hive.app_block_limit( _contexts hive.contexts_group )
    RETURNS INTEGER
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN LEAST(
          hive.app_dependencies_block_limit( _contexts )
        , ( SELECT MIN( hive.operation_stage_hold( c.current_block_num ) )
            FROM hive.operation_stage_consumer_contexts() c
            WHERE c.name = ANY( _contexts::TEXT[] ) )
    );
END;
$BODY$
;

-- Name of the registered application _context belongs to, NULL when it belongs to
-- none. hive.app_remove_context takes the context out of that application (and
-- unregisters it when it was its last context), so an uninstall script removing a
-- context it may share with an embedding application can ask first.
CREATE OR REPLACE FUNCTION hive.app_context_owner( _context TEXT )
    RETURNS TEXT
    LANGUAGE sql
    STABLE
AS
$BODY$
    SELECT a.name FROM hafd.applications a WHERE a.contexts @> ARRAY[ _context ];
$BODY$
;

-- Removes _context from the application it belongs to (if any); the application
-- is unregistered when it loses its last context. Called by hive.context_remove.
-- Changing a registration requires the same authority as hive.app_register: a role
-- that can impersonate the application's owner. Roles that bypass row level
-- security (haf_admin, which the applications' uninstall scripts connect as) are
-- let through, as the registry's own policies let them through.
CREATE OR REPLACE FUNCTION hive.app_registry_context_removed( _context hafd.context_name )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS
$BODY$
DECLARE
    __app TEXT;
    __owner TEXT;
    __contexts TEXT[];
BEGIN
    SELECT a.name, a.owner, array_remove( a.contexts, _context::TEXT ) INTO __app, __owner, __contexts
    FROM hafd.applications a WHERE a.contexts @> ARRAY[ _context::TEXT ];

    IF __app IS NULL THEN
        RETURN;
    END IF;

    IF NOT hive.can_impersonate( current_user, __owner )
       AND NOT EXISTS ( SELECT 1 FROM pg_roles r WHERE r.rolname = current_user AND ( r.rolsuper OR r.rolbypassrls ) ) THEN
        RAISE EXCEPTION 'Cannot remove context %: it belongs to application % owned by %, which role % cannot impersonate', _context, __app, __owner, current_user
            USING HINT = 'Remove it as a role that can impersonate the application owner; hive.app_context_owner( context ) names the application a context belongs to.';
    END IF;

    IF CARDINALITY( __contexts ) = 0 THEN
        RAISE WARNING 'Removing context % unregisters application %: it was its last context', _context, __app;
        PERFORM hive.app_unregister( __app );
    ELSE
        RAISE WARNING 'Removing context % from application %, which keeps contexts %', _context, __app, __contexts;
        UPDATE hafd.applications SET contexts = __contexts WHERE name = __app;
    END IF;
END;
$BODY$
;
