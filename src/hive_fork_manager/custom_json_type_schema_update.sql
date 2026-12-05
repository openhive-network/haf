-- Migration: Add custom_json_types table and custom_json_type_id column
-- This runs during extension updates to add schema objects that are normally
-- created by irreversible_blocks.sql (SCHEMA_SOURCES) on fresh installs.
-- All statements use IF NOT EXISTS for idempotent execution.

CREATE TABLE IF NOT EXISTS hafd.custom_json_types (
    id SMALLINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    custom_json_id VARCHAR(32) NOT NULL UNIQUE
);

SELECT pg_catalog.pg_extension_config_dump('hafd.custom_json_types', '');

-- The update script generator creates this table (hived_api_impl_indexes.sql on fresh installs) before
-- the update and adds it to the extension; registering it for pg_dump has to be done in the extension script.
SELECT pg_catalog.pg_extension_config_dump('hafd.custom_json_type_index_requests', '');

-- The update script generator, given --partition-account-operations, replaces a plain hafd.account_operations by a
-- partitioned table before the update (hive_update.partition_account_operations) and adds it to the extension. Registering
-- it again does nothing to a table registered already.
SELECT pg_catalog.pg_extension_config_dump('hafd.account_operations', '');

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'hafd' AND table_name = 'operations' AND column_name = 'custom_json_type_id'
    ) THEN
        ALTER TABLE hafd.operations ADD COLUMN custom_json_type_id SMALLINT DEFAULT NULL;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'hafd' AND table_name = 'operations_reversible' AND column_name = 'custom_json_type_id'
    ) THEN
        ALTER TABLE hafd.operations_reversible ADD COLUMN custom_json_type_id SMALLINT DEFAULT NULL;
    END IF;
END $$;

-- Generic partial index for all custom_json operations is NOT created by default.
-- Apps request one for the specific types they need with hive.register_custom_json_type_index().
-- This avoids indexing high-volume types like Splinterlands that most apps don't use.
--
-- The index is keyed on block number and partial on custom_json_type_id, like the ones of
-- hive.register_op_type_partial_index, so it serves block-range scans of the requested types
-- as well as whole-chain lookups of them.
-- The planner uses a partial index only when the query's custom_json_type_id condition
-- is provable at plan time: write the ids as literals (custom_json_type_id IN (2, 5)),
-- not as a function call or a parameter of a generic plan.

-- DEPRECATED: use hive.register_custom_json_type_index(), this function is going to be removed.
-- It builds the index with a plain CREATE INDEX on hafd.operations, which blocks hived's writes
-- for the whole build, and covers only the requested types hived has already met.
-- Example: SELECT hive.create_custom_json_type_index(ARRAY['follow', 'reblog', 'community', 'notify']);
-- Note: SECURITY DEFINER allows HAF apps (like hivemind) to create indexes on hafd.operations
-- without needing direct ownership of the table.
CREATE OR REPLACE FUNCTION hive.create_custom_json_type_index(_custom_json_ids TEXT[])
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    _type_ids SMALLINT[];
    _index_name TEXT;
    _where_clause TEXT;
BEGIN
    RAISE WARNING 'hive.create_custom_json_type_index() is deprecated and will be removed: it builds the index without CONCURRENTLY, blocking hived''s writes to hafd.operations. Use hive.register_custom_json_type_index(<context name>, %) instead', quote_literal(_custom_json_ids);

    -- Look up the numeric IDs for the given custom_json_id strings
    SELECT array_agg(id ORDER BY id)
    INTO _type_ids
    FROM hafd.custom_json_types
    WHERE custom_json_id = ANY(_custom_json_ids);

    IF _type_ids IS NULL OR array_length(_type_ids, 1) IS NULL THEN
        RAISE NOTICE 'No matching custom_json_type_ids found for: %', _custom_json_ids;
        RETURN;
    END IF;

    -- Build a deterministic index name from the sorted IDs
    _index_name := 'hive_operations_custom_json_types_' || array_to_string(_type_ids, '_') || '_idx';

    -- Build the WHERE clause
    _where_clause := 'custom_json_type_id IN (' || array_to_string(_type_ids, ',') || ')';

    -- Check if index already exists
    IF EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = _index_name) THEN
        RAISE NOTICE 'Index % already exists', _index_name;
        RETURN;
    END IF;

    -- Create the partial index
    RAISE NOTICE 'Creating index % for custom_json types: % (IDs: %)', _index_name, _custom_json_ids, _type_ids;
    EXECUTE format(
        'CREATE INDEX %I ON hafd.operations (custom_json_type_id) WHERE %s',
        _index_name,
        _where_clause
    );
END;
$$;

DROP FUNCTION IF EXISTS hive.lock_custom_json_type_index_requests;

-- Registers the context's requested custom_json type index once every requested type has an id,
-- and returns whether it is registered. Registering an already registered index changes nothing.
DROP FUNCTION IF EXISTS hive.register_requested_custom_json_type_index;
CREATE OR REPLACE FUNCTION hive.register_requested_custom_json_type_index(_context_id INT)
RETURNS BOOLEAN
LANGUAGE plpgsql
AS $$
DECLARE
    __context_name TEXT;
    __custom_json_ids TEXT[];
    __type_ids SMALLINT[];
    __index_name TEXT;
BEGIN
    SELECT c.name, r.custom_json_ids INTO __context_name, __custom_json_ids
    FROM hafd.custom_json_type_index_requests r
    JOIN hafd.contexts c ON c.id = r.context_id
    WHERE r.context_id = _context_id;

    SELECT array_agg(id ORDER BY id) INTO __type_ids
    FROM hafd.custom_json_types
    WHERE custom_json_id = ANY(__custom_json_ids);

    IF cardinality(__type_ids) IS DISTINCT FROM cardinality(__custom_json_ids) THEN
        RETURN FALSE;
    END IF;

    __index_name := 'hive_operations_custom_json_block_num_' || array_to_string(__type_ids, '_') || '_idx';
    IF length(__index_name) > 63 THEN
        __index_name := 'hive_operations_custom_json_block_num_' || left(md5(array_to_string(__type_ids, ',')), 20) || '_idx';
    END IF;

    PERFORM hive.register_index_dependency(__context_name, format(
        'CREATE INDEX IF NOT EXISTS %I ON hafd.operations (hafd.operation_id_to_block_num(id)) WHERE custom_json_type_id IN (%s)',
        __index_name,
        array_to_string(__type_ids, ',')
    ));

    UPDATE hafd.custom_json_type_index_requests
    SET index_name = __index_name
    WHERE context_id = _context_id AND index_name IS DISTINCT FROM __index_name;
    RETURN TRUE;
END;
$$;

-- Registers the pending requests of the contexts whose types have all appeared. A request whose last
-- type hived stored while the request was not yet committed, or was locked by the requesting
-- transaction, is left pending by hive.on_custom_json_type_added; the application's next block
-- request registers it here.
CREATE OR REPLACE FUNCTION hive.register_pending_custom_json_type_indexes(_contexts hafd.context_name[])
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
BEGIN
    FOR __context_id IN
        SELECT r.context_id
        FROM hafd.custom_json_type_index_requests r
        JOIN hafd.contexts c ON c.id = r.context_id
        WHERE r.index_name IS NULL AND c.name = ANY(_contexts)
    LOOP
        PERFORM hive.register_requested_custom_json_type_index(__context_id);
    END LOOP;
END;
$$;

-- Releases the context's custom_json type indexes other than its requested one, once that one is created:
-- until then they still serve the context's queries. One that hived is building is released
-- when it becomes created.
CREATE OR REPLACE FUNCTION hive.release_superseded_custom_json_type_indexes(_context_id INT)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    __index_name TEXT;
BEGIN
    FOR __index_name IN
        SELECT superseded.index_constraint_name
        FROM hafd.custom_json_type_index_requests requested
        JOIN hafd.indexes_constraints current_index
            ON current_index.table_name = 'hafd.operations'
           AND current_index.index_constraint_name = requested.index_name
           AND current_index.status = 'created'
        JOIN hafd.indexes_constraints superseded
            ON superseded.table_name = 'hafd.operations'
           AND superseded.index_constraint_name LIKE 'hive\_operations\_custom\_json\_block\_num\_%'
           AND superseded.index_constraint_name <> requested.index_name
           AND superseded.status <> 'creating'
           AND requested.context_id = ANY(superseded.contexts)
        WHERE requested.context_id = _context_id
    LOOP
        RAISE NOTICE 'Releasing custom_json type index % superseded for the context %', __index_name, _context_id;
        PERFORM hive.remove_index_dependency(_context_id, 'hafd.operations', __index_name);
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION hive.on_custom_json_type_added()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM hafd.custom_json_type_index_requests
        WHERE index_name IS NULL AND NEW.custom_json_id = ANY(custom_json_ids)
    ) THEN
        RETURN NULL;
    END IF;

    -- Runs in hived's transaction, which must never wait on an application. A request row locked by an
    -- application transaction is skipped and registered by hive.register_pending_custom_json_type_indexes.
    -- The index row registered here names NEW.id, which no other transaction can see yet, so that insert
    -- cannot wait either.
    FOR __context_id IN
        SELECT context_id FROM hafd.custom_json_type_index_requests
        WHERE index_name IS NULL AND NEW.custom_json_id = ANY(custom_json_ids)
        FOR UPDATE SKIP LOCKED
    LOOP
        PERFORM hive.register_requested_custom_json_type_index(__context_id);
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER hive_custom_json_type_added
AFTER INSERT ON hafd.custom_json_types
FOR EACH ROW
EXECUTE FUNCTION hive.on_custom_json_type_added();

-- Runs in the connection of hived's indexes controller, as part of its status update. A failure here would
-- make the controller treat the new index as failed and drop it, so it is reported instead; the superseded
-- indexes are then released by the context's next hive.register_custom_json_type_index call.
CREATE OR REPLACE FUNCTION hive.on_custom_json_type_index_created()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
BEGIN
    FOREACH __context_id IN ARRAY NEW.contexts
    LOOP
        BEGIN
            PERFORM hive.release_superseded_custom_json_type_indexes(__context_id);
        EXCEPTION WHEN OTHERS THEN
            RAISE WARNING 'Could not release the custom_json type indexes superseded for the context %: %', __context_id, SQLERRM;
        END;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER hive_custom_json_type_index_created
AFTER UPDATE OF status ON hafd.indexes_constraints
FOR EACH ROW
WHEN ( NEW.status = 'created' AND OLD.status <> 'created'
       AND NEW.table_name = 'hafd.operations'
       AND NEW.index_constraint_name LIKE 'hive\_operations\_custom\_json\_block\_num\_%' )
EXECUTE FUNCTION hive.on_custom_json_type_index_created();

-- Requests a partial index on hafd.operations, keyed on block number, for the given custom_json types
-- of the context. This is the supported way to index custom_json operations by type.
-- - The index is registered through hive.register_index_dependency, so hived's indexes controller
--   builds it with CREATE INDEX CONCURRENTLY.
-- - It is registered only once every requested type has an id in hafd.custom_json_types, i.e. hived
--   has met it in a block; a request made earlier is kept and acted on when the last type appears,
--   or, if that races with the request's transaction, at the context's next hive.app_next_block /
--   hive.app_next_iteration.
-- - Requesting the same set again changes nothing.
-- - A context has one such request: when it requests another set, its index for the previous set
--   is released once the index for the new set is created.
-- Raises insufficient_privilege unless the caller can impersonate the context's owner.
-- Example: SELECT hive.register_custom_json_type_index('nft_tracker_app', ARRAY['NFT']);
CREATE OR REPLACE FUNCTION hive.register_custom_json_type_index(_context_name TEXT, _custom_json_ids TEXT[])
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __context_id INT;
    __owner NAME;
    __custom_json_ids TEXT[];
BEGIN
    SELECT id, owner INTO __context_id, __owner
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __context_id IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    -- see hive.app_remove_index_dependencies
    IF NOT hive.can_impersonate( session_user, __owner )
       AND NOT has_table_privilege( session_user, 'hafd.indexes_constraints', 'UPDATE, DELETE' ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot register its custom_json type index', session_user, _context_name
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT array_agg(DISTINCT custom_json_id ORDER BY custom_json_id)
    INTO __custom_json_ids
    FROM unnest(_custom_json_ids) AS custom_json_id;

    IF __custom_json_ids IS NULL OR EXISTS (
        SELECT 1 FROM unnest(__custom_json_ids) AS custom_json_id
        WHERE custom_json_id IS NULL OR custom_json_id = '' OR length(custom_json_id) > 32
    ) THEN
        RAISE EXCEPTION 'Invalid custom_json ids %, expected a non-empty list of 1 to 32 character ids', _custom_json_ids
            USING ERRCODE = '22023';
    END IF;

    INSERT INTO hafd.custom_json_type_index_requests(context_id, custom_json_ids)
    VALUES (__context_id, __custom_json_ids)
    ON CONFLICT (context_id) DO UPDATE SET custom_json_ids = EXCLUDED.custom_json_ids, index_name = NULL
    WHERE hafd.custom_json_type_index_requests.custom_json_ids <> EXCLUDED.custom_json_ids;

    IF NOT hive.register_requested_custom_json_type_index(__context_id) THEN
        RAISE NOTICE 'custom_json type index of the context % waits for types % to appear', _context_name
            , ARRAY( SELECT unnest(__custom_json_ids) EXCEPT SELECT custom_json_id FROM hafd.custom_json_types );
    END IF;
    PERFORM hive.release_superseded_custom_json_type_indexes(__context_id);
END;
$$;

-- The CREATE INDEX command of the op-type partial index for the given ids, which must be sorted,
-- distinct and present in hafd.operation_types. The key is block_num (matching range queries)
-- with op_type_id in the WHERE clause. The name, hive_operations_op_types_<ids>_idx, is the one
-- existing nodes already have the index under; a name longer than PostgreSQL's 63 characters
-- uses a hash of the ids instead.
CREATE OR REPLACE FUNCTION hive.op_type_partial_index_command(_op_type_ids SMALLINT[])
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    __index_name TEXT;
BEGIN
    __index_name := 'hive_operations_op_types_' || array_to_string(_op_type_ids, '_') || '_idx';
    IF length(__index_name) > 63 THEN
        __index_name := 'hive_operations_op_types_' || left(md5(array_to_string(_op_type_ids, ',')), 20) || '_idx';
    END IF;

    RETURN format(
        'CREATE INDEX IF NOT EXISTS %I ON hafd.operations (hafd.operation_id_to_block_num(id)) WHERE op_type_id IN (%s)',
        __index_name,
        array_to_string(_op_type_ids, ',')
    );
END;
$$;

-- Requests a partial index on hafd.operations, keyed on block number, for the given operation types
-- of the context. Apps that only process a few op types (e.g., reputation_tracker uses 3 out of ~100+)
-- read their block ranges through it; it is ~97% smaller than the full index.
-- - The index is registered through hive.register_index_dependency, so hived never waits on its build:
--   requested before HAF leaves the massive sync, it is built by hive.restore_indexes when HAF enters
--   LIVE; requested later, hived's indexes controller builds it with CREATE INDEX CONCURRENTLY.
-- - Contexts requesting the same set share one index, which is dropped when no context needs it.
-- - An index that already exists under its name is registered as created, not rebuilt.
-- - Requesting the same set again changes nothing.
-- Raises insufficient_privilege unless the caller can impersonate the context's owner,
-- and invalid_parameter_value for an empty list or an id missing from hafd.operation_types.
-- Example: SELECT hive.register_op_type_partial_index('reptracker_app', ARRAY[17, 61, 72]::SMALLINT[]);
CREATE OR REPLACE FUNCTION hive.register_op_type_partial_index(_context_name TEXT, _op_type_ids SMALLINT[])
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    __owner NAME;
    __op_type_ids SMALLINT[];
    __parsed RECORD;
BEGIN
    SELECT owner INTO __owner
    FROM hafd.contexts
    WHERE name = _context_name;

    IF __owner IS NULL THEN
        RAISE EXCEPTION 'Context "%" not found in hafd.contexts', _context_name;
    END IF;

    -- see hive.app_remove_index_dependencies
    IF NOT hive.can_impersonate( session_user, __owner )
       AND NOT has_table_privilege( session_user, 'hafd.indexes_constraints', 'UPDATE, DELETE' ) THEN
        RAISE EXCEPTION 'User % is not an owner of context % and cannot register its op type index', session_user, _context_name
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT array_agg(ot.id ORDER BY ot.id)
    INTO __op_type_ids
    FROM hafd.operation_types ot
    WHERE ot.id = ANY(_op_type_ids);

    IF __op_type_ids IS NULL OR EXISTS (
        SELECT 1 FROM unnest(_op_type_ids) AS op_type_id
        WHERE op_type_id IS NULL OR op_type_id <> ALL(__op_type_ids)
    ) THEN
        RAISE EXCEPTION 'Invalid operation type ids %, expected a non-empty list of ids from hafd.operation_types', _op_type_ids
            USING ERRCODE = '22023';
    END IF;

    SELECT * INTO __parsed FROM hive.parse_create_index_command(hive.op_type_partial_index_command(__op_type_ids));
    PERFORM hive.register_index_dependency(_context_name, __parsed.canonicalized_command);

    -- what a massive sync gives the index when it saves it: kept, like the core block-number indexes
    UPDATE hafd.indexes_constraints
    SET massive_sync_class = hive.default_massive_sync_index_class(table_name, index_constraint_name)
    WHERE table_name = __parsed.table_name AND index_constraint_name = __parsed.index_name
      AND massive_sync_class IS NULL;
END;
$$;

-- DEPRECATED: use hive.register_op_type_partial_index(), this function is going to be removed.
-- It requests the index of hive.register_op_type_partial_index without a context: hived builds it
-- (it no longer builds it itself, which blocked hived's writes to hafd.operations), and it is
-- dropped only when a context that registers the same index releases it. Unknown ids are skipped.
-- Note: SECURITY DEFINER allows HAF apps to request indexes on hafd.operations
-- without needing direct ownership of the table.
CREATE OR REPLACE FUNCTION hive.create_op_type_partial_index(_op_type_ids SMALLINT[])
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = hive, hafd, pg_catalog
AS $$
DECLARE
    _valid_ids SMALLINT[];
    __parsed RECORD;
BEGIN
    RAISE WARNING 'hive.create_op_type_partial_index() is deprecated and will be removed: it only requests the index, which hived builds later. Use hive.register_op_type_partial_index(<context name>, %) instead', quote_literal(_op_type_ids);

    -- Validate that all provided IDs exist in hafd.operation_types
    SELECT array_agg(ot.id ORDER BY ot.id)
    INTO _valid_ids
    FROM hafd.operation_types ot
    WHERE ot.id = ANY(_op_type_ids);

    IF _valid_ids IS NULL OR array_length(_valid_ids, 1) IS NULL THEN
        RAISE NOTICE 'No matching operation type IDs found for: %', _op_type_ids;
        RETURN;
    END IF;

    IF array_length(_valid_ids, 1) != array_length(_op_type_ids, 1) THEN
        RAISE WARNING 'Some operation type IDs were not found. Requested: %, found: %', _op_type_ids, _valid_ids;
    END IF;

    SELECT * INTO __parsed FROM hive.parse_create_index_command(hive.op_type_partial_index_command(_valid_ids));

    RAISE NOTICE 'Requesting index % for operation type IDs: %', __parsed.index_name, _valid_ids;
    INSERT INTO hafd.indexes_constraints(
        table_name, index_constraint_name, command, is_constraint, is_index, is_foreign_key, status, contexts, massive_sync_class
    )
    VALUES (
        __parsed.table_name,
        __parsed.index_name,
        __parsed.canonicalized_command,
        FALSE,
        TRUE,
        FALSE,
        CASE WHEN EXISTS (
            SELECT 1 FROM pg_indexes WHERE schemaname = 'hafd' AND indexname = __parsed.index_name
        ) THEN 'created'::hafd.index_status ELSE 'missing'::hafd.index_status END,
        '{}',
        hive.default_massive_sync_index_class(__parsed.table_name, __parsed.index_name)
    )
    ON CONFLICT (table_name, index_constraint_name) DO NOTHING;
END;
$$;

-- Migration: Add op_type_id column to account_operations tables
-- This column stores the operation type, previously derivable from operation_id encoding.
-- After the encoding change (removing type from operation_id), it must be stored explicitly.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'hafd' AND table_name = 'account_operations' AND column_name = 'op_type_id'
    ) THEN
        ALTER TABLE hafd.account_operations ADD COLUMN op_type_id SMALLINT;
        -- Backfill from old encoding where type was stored in lowest 8 bits
        UPDATE hafd.account_operations SET op_type_id = (operation_id & 255)::smallint WHERE op_type_id IS NULL;
        ALTER TABLE hafd.account_operations ALTER COLUMN op_type_id SET NOT NULL;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'hafd' AND table_name = 'account_operations_reversible' AND column_name = 'op_type_id'
    ) THEN
        ALTER TABLE hafd.account_operations_reversible ADD COLUMN op_type_id SMALLINT;
        UPDATE hafd.account_operations_reversible SET op_type_id = (operation_id & 255)::smallint WHERE op_type_id IS NULL;
        ALTER TABLE hafd.account_operations_reversible ALTER COLUMN op_type_id SET NOT NULL;
    END IF;
END $$;
