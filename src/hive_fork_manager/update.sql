/**
  The file defines all things which are used only during update
 */

DROP SCHEMA IF EXISTS hive_update CASCADE;
CREATE SCHEMA hive_update;

/**
Saves a view or materialized view in `deps_saved_ddl`, under its own schema and name and without the views built on it:
its definition, rules (or indexes, for a materialized view), owner, privileges and comments. Each view built on it is
saved on its own, so a view built on several saved views is saved once. Use function `deps_restore_dependencies` to
restore it. Based on http://pretius.com/postgresql-stop-worrying-about-table-and-view-dependencies/, with the DDL of
rules by Wojciech Barcik wbarcik@syncad.com.
*/
CREATE OR REPLACE FUNCTION hive_update.deps_save_view( _view OID )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    -- the saved definitions name every object with its schema, so they do not depend on the restoring session's search_path
    SET search_path = ''
AS $BODY$
DECLARE
    __schema TEXT;
    __name TEXT;
    __kind "char";
BEGIN
    SELECT n.nspname, c.relname, c.relkind INTO __schema, __name, __kind
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.oid = _view;

    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT __schema, __name, 'COMMENT ON ' || CASE WHEN __kind = 'm' THEN 'MATERIALIZED VIEW' ELSE 'VIEW' END
                             || ' ' || __schema || '.' || __name || ' IS ''' || replace( d.description, '''', '''''' ) || ''';'
    FROM pg_description d
    WHERE d.objoid = _view AND d.classoid = 'pg_class'::regclass AND d.objsubid = 0 AND d.description IS NOT NULL;

    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT __schema, __name, 'COMMENT ON COLUMN ' || __schema || '.' || __name || '.' || a.attname
                             || ' IS ''' || replace( d.description, '''', '''''' ) || ''';'
    FROM pg_attribute a
    JOIN pg_description d ON d.objoid = a.attrelid AND d.classoid = 'pg_class'::regclass AND d.objsubid = a.attnum
    WHERE a.attrelid = _view AND d.description IS NOT NULL;

    -- statements are restored in reverse order: the owner, then the privileges reset, then the grants in their original order
    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT __schema, __name, format( 'GRANT %s ON %I.%I TO %s%s', acl.privilege_type, __schema, __name,
                                     CASE WHEN acl.grantee = 0 THEN 'PUBLIC' ELSE quote_ident( pg_get_userbyid( acl.grantee ) ) END,
                                     CASE WHEN acl.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END )
    FROM pg_class c
    CROSS JOIN LATERAL aclexplode( c.relacl ) WITH ORDINALITY AS acl
    WHERE c.oid = _view
    ORDER BY acl.ordinality DESC;

    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT __schema, __name, format( 'REVOKE ALL ON %I.%I FROM PUBLIC, %I', __schema, __name, pg_get_userbyid( c.relowner ) )
    FROM pg_class c
    WHERE c.oid = _view AND c.relacl IS NOT NULL;

    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT __schema, __name, format( 'ALTER %s %I.%I OWNER TO %I', CASE WHEN __kind = 'm' THEN 'MATERIALIZED VIEW' ELSE 'VIEW' END,
                                     __schema, __name, pg_get_userbyid( c.relowner ) )
    FROM pg_class c
    WHERE c.oid = _view;

    IF __kind = 'v' THEN
        INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
        SELECT __schema, __name, definition
        FROM pg_catalog.pg_rules
        WHERE schemaname = __schema AND tablename = __name;

        INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
        SELECT __schema, __name, 'CREATE VIEW ' || __schema || '.' || __name || ' AS ' || view_definition
        FROM information_schema.views
        WHERE table_schema = __schema AND table_name = __name;
    ELSE
        INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
        SELECT __schema, __name, pg_get_indexdef( i.indexrelid )
        FROM pg_index i
        WHERE i.indrelid = _view;

        INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
        SELECT __schema, __name, 'CREATE MATERIALIZED VIEW ' || __schema || '.' || __name || ' AS ' || definition
        FROM pg_matviews
        WHERE schemaname = __schema AND matviewname = __name;
    END IF;
END;
$BODY$;


CREATE OR REPLACE FUNCTION hive_update.deps_restore_dependencies(
    p_view_schema character varying,
    p_view_name character varying
)
    RETURNS void
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE
    -- Like pg_restore: a routine body is not validated, and its SET clauses are not applied to the restoring session
    -- (which may refuse them, e.g. temp_buffers once it has used a temporary table). Both settings, and the
    -- search_path set below, are reverted when the function returns.
    SET check_function_bodies = off
    SET search_path = pg_catalog
AS $BODY$
/**
From http://pretius.com/postgresql-stop-worrying-about-table-and-view-dependencies/

Restores an object saved by function `deps_save_view` or `deps_save_routine`.
*/
declare
    v_curr record;
begin
    perform set_config( 'search_path', format( '%I, hive, hafd, public', p_view_schema ), true );
    for v_curr in
        (
            select deps_ddl_to_run
            from hafd.deps_saved_ddl
            where deps_view_schema = p_view_schema and deps_view_name = p_view_name
            order by deps_id desc
        ) loop
            execute v_curr.deps_ddl_to_run;
        end loop;
    delete from hafd.deps_saved_ddl
    where deps_view_schema = p_view_schema and deps_view_name = p_view_name;
end;
$BODY$;

/**
Objects outside the extension that `DROP SCHEMA hive CASCADE`, which starts every update script,
would drop with the schema: the closure of pg_depend over normal, automatic and internal dependencies,
starting from the hive schema. An internal part (a view's rewrite rule, a row type) stands for the
object that owns it, and a column of a view for the whole view.
*/
CREATE OR REPLACE FUNCTION hive_update.find_hive_dependents()
    RETURNS TABLE( classid OID, objid OID, objsubid INTEGER, object_type TEXT, object_schema TEXT, object_identity TEXT )
    LANGUAGE sql
    STABLE
AS $BODY$
WITH RECURSIVE dropped( classid, objid, objsubid ) AS (
    SELECT 'pg_namespace'::regclass::oid, 'hive'::regnamespace::oid, 0
    UNION
    SELECT dependent.classid, dependent.objid, dependent.objsubid
    FROM dropped
    CROSS JOIN LATERAL (
        SELECT d.classid, d.objid, d.objsubid
        FROM pg_depend d
        WHERE d.refclassid = dropped.classid AND d.refobjid = dropped.objid
          AND ( dropped.objsubid = 0 OR d.refobjsubid = dropped.objsubid )
          AND d.deptype IN ( 'n', 'a', 'i' )
        UNION ALL
        SELECT d.refclassid, d.refobjid, 0
        FROM pg_depend d
        WHERE d.classid = dropped.classid AND d.objid = dropped.objid AND d.deptype = 'i'
    ) AS dependent
),
normalized AS (
    SELECT DISTINCT
        dropped.classid,
        dropped.objid,
        CASE WHEN dropped.classid = 'pg_class'::regclass AND c.relkind IN ( 'v', 'm' ) THEN 0 ELSE dropped.objsubid END AS objsubid
    FROM dropped
    LEFT JOIN pg_class c ON dropped.classid = 'pg_class'::regclass AND c.oid = dropped.objid
)
SELECT normalized.classid, normalized.objid, normalized.objsubid, o.type, s.object_schema, o.identity
FROM normalized
CROSS JOIN LATERAL pg_identify_object( normalized.classid, normalized.objid, normalized.objsubid ) AS o
CROSS JOIN LATERAL pg_identify_object_as_address( normalized.classid, normalized.objid, normalized.objsubid ) AS a
-- an object without a schema of its own (a column default, a trigger) is addressed by its table's schema first
CROSS JOIN LATERAL ( SELECT COALESCE( o.schema, a.object_names[ 1 ] ) AS object_schema ) AS s
WHERE s.object_schema NOT IN ( 'hive', 'hafd', 'hive_update', 'pg_toast' )
  AND NOT EXISTS (
      SELECT 1 FROM pg_depend part
      WHERE part.classid = normalized.classid AND part.objid = normalized.objid AND part.deptype = 'i'
  )
  AND NOT EXISTS (
      SELECT 1 FROM pg_depend member
      JOIN pg_extension e ON e.oid = member.refobjid AND e.extname = 'hive_fork_manager'
      WHERE member.classid = normalized.classid AND member.objid = normalized.objid
        AND member.refclassid = 'pg_extension'::regclass AND member.deptype = 'e'
  )
$BODY$;

/**
Saves a function or procedure in `deps_saved_ddl`, under its schema and signature, as one statement
list: its definition, owner, privileges and comment. Use function `deps_restore_dependencies` to restore it.
*/
CREATE OR REPLACE FUNCTION hive_update.deps_save_routine( _routine OID )
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    -- the saved definition names every object outside pg_catalog with its schema
    SET search_path = ''
AS $BODY$
DECLARE
    __kind TEXT;
    __signature TEXT := _routine::regprocedure::text;
BEGIN
    SELECT CASE WHEN p.prokind = 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END INTO __kind
    FROM pg_proc p
    WHERE p.oid = _routine;

    INSERT INTO hafd.deps_saved_ddl( deps_view_schema, deps_view_name, deps_ddl_to_run )
    SELECT
          n.nspname
        , left( format( '%s(%s)', p.proname, pg_get_function_identity_arguments( p.oid ) ), 255 )
        , concat_ws( E';\n'
            , pg_get_functiondef( p.oid )
            , format( 'ALTER %s %s OWNER TO %I', __kind, __signature, pg_get_userbyid( p.proowner ) )
            , CASE WHEN p.proacl IS NOT NULL THEN
                format( 'REVOKE ALL ON %s %s FROM PUBLIC, %I', __kind, __signature, pg_get_userbyid( p.proowner ) )
              END
            , (
                SELECT string_agg(
                      format( 'GRANT %s ON %s %s TO %s%s'
                        , acl.privilege_type
                        , __kind
                        , __signature
                        , CASE WHEN acl.grantee = 0 THEN 'PUBLIC' ELSE quote_ident( pg_get_userbyid( acl.grantee ) ) END
                        , CASE WHEN acl.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END )
                    , E';\n' ORDER BY acl.ordinality )
                FROM aclexplode( p.proacl ) WITH ORDINALITY AS acl
              )
            , CASE WHEN d.description IS NOT NULL THEN
                format( 'COMMENT ON %s %s IS %L', __kind, __signature, d.description )
              END
          )
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    LEFT JOIN pg_description d ON d.objoid = p.oid AND d.classoid = 'pg_proc'::regclass AND d.objsubid = 0
    WHERE p.oid = _routine;
END;
$BODY$;

/**
Saves in `deps_saved_ddl` every view, materialized view, function and procedure that the update would
drop with the hive schema (see `find_hive_dependents`). They are not dropped here: the update drops them,
and `restore_hive_dependents` recreates them afterwards. Raises an exception naming every other object
the update would drop, because it cannot be restored. Returns a line for each saved object.
*/
CREATE OR REPLACE FUNCTION hive_update.save_hive_dependents()
    RETURNS SETOF TEXT
    LANGUAGE plpgsql
    VOLATILE
AS $BODY$
DECLARE
    __unsupported TEXT;
    __object RECORD;
BEGIN
    CREATE TEMP TABLE hive_dependents ON COMMIT DROP AS
    SELECT d.*, c.relkind, p.prokind
    FROM hive_update.find_hive_dependents() d
    LEFT JOIN pg_class c ON d.classid = 'pg_class'::regclass AND c.oid = d.objid
    LEFT JOIN pg_proc p ON d.classid = 'pg_proc'::regclass AND p.oid = d.objid;

    SELECT string_agg( format( '%s %s', d.object_type, d.object_identity ), ', ' ORDER BY d.object_identity ) INTO __unsupported
    FROM hive_dependents d
    WHERE NOT COALESCE( d.relkind IN ( 'v', 'm' ) AND d.objsubid = 0, FALSE )
      AND NOT COALESCE( d.prokind IN ( 'f', 'p', 'w' ), FALSE )
      -- an index of a materialized view is saved with the view
      AND NOT EXISTS (
          SELECT 1 FROM pg_index i JOIN pg_class m ON m.oid = i.indrelid AND m.relkind = 'm'
          WHERE d.relkind = 'i' AND i.indexrelid = d.objid
      );

    IF __unsupported IS NOT NULL THEN
        RAISE EXCEPTION 'The update would drop objects that depend on the hive schema and cannot be restored: %', __unsupported
            USING HINT = 'Drop them before the update and recreate them after it.';
    END IF;

    -- each view is saved on its own: restore_hive_dependents restores a view once the views it is built on are restored,
    -- whichever saved views they are
    FOR __object IN
        SELECT v.objid, v.object_schema, c.relname
        FROM hive_dependents v
        JOIN pg_class c ON c.oid = v.objid
        WHERE v.relkind IN ( 'v', 'm' )
        ORDER BY v.object_identity
    LOOP
        PERFORM hive_update.deps_save_view( __object.objid );
        RETURN NEXT format( 'Saving %s.%s', __object.object_schema, __object.relname );
    END LOOP;

    FOR __object IN
        SELECT r.objid, r.object_identity FROM hive_dependents r WHERE r.prokind IN ( 'f', 'p', 'w' ) ORDER BY r.object_identity
    LOOP
        PERFORM hive_update.deps_save_routine( __object.objid );
        RETURN NEXT format( 'Saving %s', __object.object_identity );
    END LOOP;
END;
$BODY$;

/**
Restores everything saved in `deps_saved_ddl`. An object whose restore fails is retried once the others
are restored, as it may need one of them (a view built on other saved views, a function returning a view's row type,
a view calling a function).
Raises an exception naming each object that still cannot be restored, so the update fails instead of losing it.
Returns a line for each restored object.
*/
CREATE OR REPLACE FUNCTION hive_update.restore_hive_dependents()
    RETURNS SETOF TEXT
    LANGUAGE plpgsql
    VOLATILE
AS $BODY$
DECLARE
    __saved RECORD;
    __restored_any BOOLEAN;
    __failures TEXT;
BEGIN
    LOOP
        __restored_any := FALSE;
        __failures := NULL;
        FOR __saved IN
            SELECT deps_view_schema AS object_schema, deps_view_name AS object_name
            FROM hafd.deps_saved_ddl
            GROUP BY deps_view_schema, deps_view_name
            ORDER BY max( deps_id ) DESC
        LOOP
            BEGIN
                PERFORM hive_update.deps_restore_dependencies( __saved.object_schema, __saved.object_name );
                __restored_any := TRUE;
                RETURN NEXT format( 'Restoring %s.%s', __saved.object_schema, __saved.object_name );
            -- any error: the next pass retries the object, and the exception below reports what still fails
            EXCEPTION WHEN OTHERS THEN
                __failures := concat_ws( E'\n', __failures, format( '%s.%s: %s', __saved.object_schema, __saved.object_name, SQLERRM ) );
            END;
        END LOOP;
        EXIT WHEN __failures IS NULL OR NOT __restored_any;
    END LOOP;

    IF __failures IS NOT NULL THEN
        RAISE EXCEPTION E'Could not restore objects that depend on the hive schema:\n%', __failures;
    END IF;
END;
$BODY$;

/**
Creates hive.context_view_horizon, which the updated extension no longer has, so the saved context views that read their
horizon through it as InitPlans (the views of a database that had 'initplan' in hafd.context_view_horizon_mode, or was
updated from a version generating them so) can be restored. recreate_outdated_context_views then regenerates them, and
drop_initplan_context_view_horizon drops the function again.
*/
CREATE OR REPLACE FUNCTION hive_update.create_initplan_context_view_horizon()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS $BODY$
BEGIN
    IF to_regprocedure( 'hive.context_view_horizon(text)' ) IS NOT NULL THEN
        RETURN;
    END IF;

    CREATE FUNCTION hive.context_view_horizon(
          _context TEXT
        , OUT min_block INTEGER
        , OUT irreversible_block INTEGER
        , OUT current_block_num INTEGER
        , OUT fork_id BIGINT
        , OUT reversible_range BOOLEAN
    )
        LANGUAGE sql
        STABLE
    AS $FUNCTION$
        SELECT
              LEAST( hc.irreversible_block, hc.current_block_num )
            , hc.irreversible_block
            , hc.current_block_num
            , hc.fork_id
            , hc.current_block_num > hc.irreversible_block AND hc.is_forking
        FROM hafd.contexts hc
        WHERE hc.name = _context
    $FUNCTION$;
END;
$BODY$;

/**
Drops hive.context_view_horizon, created by create_initplan_context_view_horizon. Raises an exception when an object
still depends on it, so the update fails instead of dropping that object.
*/
CREATE OR REPLACE FUNCTION hive_update.drop_initplan_context_view_horizon()
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
AS $BODY$
BEGIN
    DROP FUNCTION IF EXISTS hive.context_view_horizon( TEXT );
END;
$BODY$;

/**
Recreates, with the updated extension's generators, every view of a context that has an outdated shape:
- it still reads the context's horizon by joining `<schema>.context_data_view`, the shape of the views before they
  read it through a function. Such views do not depend on the hive schema, so the update neither saves nor drops them.
- it reads the horizon through hive.context_view_horizon as InitPlans (see create_initplan_context_view_horizon).
- it reads the horizon, hive.context_view_shape names a shape for it, and its comment is not that shape. The update
  restores such views as they were, with their comment.
Views showing all irreversible data (those of a detached context) read no horizon and are left as they are.
Returns a line for each recreated view.
*/
CREATE OR REPLACE FUNCTION hive_update.recreate_outdated_context_views()
    RETURNS SETOF TEXT
    LANGUAGE plpgsql
    VOLATILE
AS $BODY$
DECLARE
    __view RECORD;
BEGIN
    FOR __view IN
        SELECT hc.name AS context_name, hc.schema, v.view_name, v.create_function
        FROM hafd.contexts hc
        CROSS JOIN ( VALUES
              ( 'blocks_view', 'hive.create_blocks_view' )
            , ( 'transactions_view', 'hive.create_transactions_view' )
            , ( 'operations_view', 'hive.create_operations_view' )
            , ( 'operations_view_extended', 'hive.create_operations_view_extended' )
            , ( 'transactions_multisig_view', 'hive.create_signatures_view' )
            , ( 'accounts_view', 'hive.create_accounts_view' )
            , ( 'account_operations_view', 'hive.create_account_operations_view' )
            , ( 'applied_hardforks_view', 'hive.create_applied_hardforks_view' )
        ) AS v( view_name, create_function )
        CROSS JOIN LATERAL ( SELECT to_regclass( format( '%I.%I', hc.schema, v.view_name ) ) AS oid ) cv
        CROSS JOIN LATERAL (
            SELECT
                  bool_or( d.refclassid = 'pg_class'::regclass AND d.refobjid = to_regclass( format( '%I.context_data_view', hc.schema ) ) ) AS reads_context_data_view
                , bool_or( d.refclassid = 'pg_proc'::regclass AND d.refobjid = to_regprocedure( 'hive.context_view_horizon(text)' ) ) AS reads_initplan
                , bool_or( d.refclassid = 'pg_proc'::regclass AND d.refobjid = 'hive.context_view_horizon_min_block(text)'::regprocedure ) AS reads_c
            FROM pg_rewrite r
            JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid
            WHERE r.ev_class = cv.oid
        ) dep
        WHERE dep.reads_context_data_view
           OR dep.reads_initplan
           OR (
                  dep.reads_c
              AND hive.context_view_shape( v.view_name ) IS NOT NULL
              AND hive.context_view_shape( v.view_name ) IS DISTINCT FROM obj_description( cv.oid, 'pg_class' )
           )
        ORDER BY hc.name, v.view_name
    LOOP
        EXECUTE format( 'SELECT %s( %L )', __view.create_function, __view.context_name );
        RETURN NEXT format( 'Recreating %I.%I', __view.schema, __view.view_name );
    END LOOP;
END;
$BODY$;

CREATE TYPE hive_update.verify_table_schema AS(
   table_name TEXT,
   table_schema TEXT,
   table_schema_hash UUID,
   columns_hash UUID,
   constraints_hash UUID,
   indexes_hash UUID,
   table_columns TEXT,
   table_constraints TEXT,
   table_indexes TEXT
);

CREATE TYPE hive_update.state_provider_and_hash AS(
   provider hafd.state_providers,
   hash TEXT
);

DROP FUNCTION IF EXISTS hive_update.calculate_table_schema_hash;
CREATE FUNCTION hive_update.calculate_table_schema_hash(schema_name TEXT,_table_name TEXT)
    RETURNS hive_update.verify_table_schema
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    schemarow    hive_update.verify_table_schema;
    _columns   TEXT;
    _constraints   TEXT;
    _indexes    TEXT;
BEGIN
    SELECT string_agg(c.agg_columns, ' | ') AS columns INTO _columns
    FROM
        (SELECT
             array_to_string(
                     ARRAY[
                         column_name, data_type], ', ', '* ') as agg_columns
         FROM
             information_schema.columns isc
         WHERE table_name=_table_name AND
             table_schema=schema_name
         ORDER BY
             column_name ASC) c;
    IF _columns IS NULL THEN
        _columns = 'EMPTY';
    END IF;

-- concatenation of constraints

    SELECT string_agg(cc.agg_constraints, ' | ') AS columns INTO _constraints
    FROM
        (SELECT
             array_to_string(
                     ARRAY[
                         constraint_name, constraint_type, is_deferrable, initially_deferred, enforced], ', ', '* ') as agg_constraints
         FROM
             information_schema.table_constraints
         WHERE table_name=_table_name AND
             constraint_schema=schema_name AND
             NOT constraint_type='CHECK'
         ORDER BY
             constraint_name ASC) cc;
    IF _constraints IS NULL THEN
        _constraints = 'EMPTY';
    END IF;

-- concatenation of indexes

    SELECT string_agg(idx.agg_indexes, ' | ') AS indexes INTO _indexes
    FROM
        (SELECT
             array_to_string(
                     ARRAY[
                         t.relname,
                         i.relname,
                         a.attname], ', ', '* ') as agg_indexes
         from
             pg_class t,
             pg_class i,
             pg_index ix,
             pg_attribute a
         where
             t.oid = ix.indrelid
           and i.oid = ix.indexrelid
           and a.attrelid = t.oid
           and a.attnum = ANY(ix.indkey)
           and t.relkind IN ( 'r', 'p' ) -- a partitioned table's own indexes, as a plain one's
           and t.relname like _table_name
           and t.relnamespace = (SELECT oid from pg_catalog.pg_namespace where nspname=schema_name)
         order by
             t.relname,
             i.relname,
             a.attname ASC) idx;
    IF _indexes IS NULL THEN
        _indexes = 'EMPTY';
    END IF;

    schemarow.table_name := _table_name;
    --    schemarow.table_schema := (_columns || _constraints || _indexes);
    schemarow.table_schema := (_columns);
    schemarow.table_schema_hash := MD5(_columns || _constraints || _indexes)::uuid;
    schemarow.columns_hash := MD5(_columns)::uuid;
    schemarow.constraints_hash := MD5(_constraints)::uuid;
    schemarow.indexes_hash := MD5(_indexes)::uuid;
    schemarow.table_columns := _columns;
    schemarow.table_constraints := _constraints;
    schemarow.table_indexes := _indexes;
    RETURN schemarow;
END;
$BODY$;

DROP FUNCTION IF EXISTS hive_update.calculate_state_provider_hash;
CREATE FUNCTION hive_update.calculate_state_provider_hash(_provider hafd.state_providers )
    RETURNS TEXT --md5 of start_provider function
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __md5     TEXT;
BEGIN
       -- to avoid complications with establish state providers and their tables ( it wil require
       -- to create artificial context and register state providers into it ), only hash of code
       -- which creates sp tables is taken into consideration
       EXECUTE format( 'SELECT MD5(pg_get_functiondef(''hive.start_provider_%s''::regproc))', _provider )
       INTO __md5;
       RETURN __md5;
END;
$BODY$;

DROP FUNCTION IF EXISTS hive_update.calculate_state_provider_hashes;
CREATE FUNCTION hive_update.calculate_state_provider_hashes( include_providers hafd.state_providers[] )
    RETURNS SETOF hive_update.state_provider_and_hash
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN
    RETURN QUERY
        SELECT
              sp.* as provider
            , hive_update.calculate_state_provider_hash(sp.*) as hash
        FROM unnest(include_providers) as sp
        -- a provider removed from HAF (KEYAUTH) stays in hafd.state_providers, as an enum value cannot be dropped
        WHERE to_regproc(format('hive.start_provider_%s', sp)) IS NOT NULL;
END;
$BODY$;



-- calculate hafd schema hash
DROP FUNCTION IF EXISTS hive_update.calculate_schema_hash;
CREATE FUNCTION hive_update.calculate_schema_hash()
    RETURNS SETOF hive_update.verify_table_schema
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
BEGIN

    RETURN QUERY SELECT (hive_update.calculate_table_schema_hash( 'hafd', ist.table_name)).*
    FROM information_schema.tables ist
    LEFT JOIN hafd.registered_tables hrt ON ist.table_name ILIKE hrt.shadow_table_name
    LEFT JOIN hafd.state_providers_registered spr ON ist.table_name ILIKE ANY( spr.tables )
    WHERE ist.table_schema = 'hafd'
    AND ist.table_type = 'BASE TABLE'
    AND hrt.shadow_table_name IS NULL -- is not a shadow table
    AND spr.tables IS NULL -- is not a state provider table
    AND ist.table_name NOT LIKE 'operation\_stage\_chunk\_%' -- is not a chunk of the operation stage, which hived drops
    -- is not a partition, e.g. of hafd.account_operations, whose partitions its reorder replaces and a database
    -- created before it was partitioned lacks; the partitioned table itself is compared
    AND NOT EXISTS( SELECT 1 FROM pg_class c WHERE c.relnamespace = 'hafd'::regnamespace AND c.relname = ist.table_name AND c.relispartition )
    ORDER BY ist.table_name;
END;
$BODY$
;

DROP FUNCTION IF EXISTS hive_update.create_database_hash;
CREATE FUNCTION hive_update.create_database_hash(include_providers hafd.state_providers[] = enum_range(NULL::hafd.state_providers))
    RETURNS UUID
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    _tmp TEXT;
    _provider_hashes TEXT;
BEGIN
    SELECT string_agg(table_schema, ' | ') FROM hive_update.calculate_schema_hash() INTO _tmp;
    SELECT string_agg(provider || hash, ' | ') FROM hive_update.calculate_state_provider_hashes(include_providers) INTO _provider_hashes;
    IF _provider_hashes IS NOT NULL THEN
        _tmp = _tmp || _provider_hashes;
    END IF;
    RETURN MD5(_tmp)::uuid;
END;
$BODY$
;

DROP FUNCTION IF EXISTS hive_update.get_used_state_providers;
CREATE FUNCTION hive_update.get_used_state_providers()
    RETURNS hafd.state_providers[]
    LANGUAGE plpgsql
    STABLE
AS
$BODY$
DECLARE
    __result hafd.state_providers[];
BEGIN
    SELECT ARRAY_AGG( DISTINCT sp.state_provider ) INTO __result
    FROM hafd.state_providers_registered sp;

    RETURN COALESCE( __result, ARRAY[]::hafd.state_providers[] );
END;
$BODY$
;
