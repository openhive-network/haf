--- Helper function able to verify roles authority relationship and returns true when _role_to_check has granted rights to impersonate as _required_role.
--- Supports both direct grants and role membership chains.
CREATE OR REPLACE FUNCTION hive.can_impersonate(_role_to_check IN TEXT, _required_role IN TEXT)
RETURNS BOOLEAN
LANGUAGE 'plpgsql'
STABLE
AS
$$
DECLARE
  __retval BOOLEAN := FALSE;
BEGIN
  --- Trivial case
  IF (_role_to_check = _required_role) THEN
    RETURN TRUE;
  END IF;

  WITH RECURSIVE role_membership AS MATERIALIZED
  (
     SELECT oid FROM pg_roles WHERE rolname = _role_to_check
     UNION
     SELECT m.roleid
     FROM role_membership rm
     JOIN pg_auth_members m ON m.member = rm.oid
  ),membership AS
  (
    SELECT oid::regrole::text AS rolename FROM role_membership
  )
  SELECT into __retval EXISTS(SELECT NULL FROM membership m WHERE m.rolename = _required_role);

--raise notice '_role_to_check: %, _required_role: %', _role_to_check, _required_role;
  RETURN __retval;
END
$$
;


ALTER TABLE hafd.operation_types OWNER TO hived_group;
ALTER TABLE hafd.custom_json_types OWNER TO hived_group;
ALTER TABLE hafd.blocks OWNER TO hived_group;
ALTER TABLE hafd.transactions OWNER TO hived_group;
ALTER TABLE hafd.operations OWNER TO hived_group;
ALTER TABLE hafd.transactions_multisig OWNER TO hived_group;
ALTER TABLE hafd.accounts OWNER TO hived_group;
ALTER TABLE hafd.account_operations OWNER TO hived_group;
-- a database created before hafd.account_operations was partitioned has no default partition
ALTER TABLE IF EXISTS hafd.account_operations_default OWNER TO hived_group;
ALTER TABLE hafd.hive_state OWNER TO hived_group;
ALTER TABLE hafd.blocks_reversible OWNER TO hived_group;
ALTER TABLE hafd.transactions_reversible OWNER TO hived_group;
ALTER TABLE hafd.operations_reversible OWNER TO hived_group;
ALTER TABLE hafd.transactions_multisig_reversible OWNER TO hived_group;
ALTER TABLE hafd.accounts_reversible OWNER TO hived_group;
ALTER TABLE hafd.account_operations_reversible OWNER TO hived_group;
ALTER TABLE hafd.applied_hardforks OWNER TO hived_group;
ALTER TABLE hafd.applied_hardforks_reversible OWNER TO hived_group;
ALTER TABLE hafd.write_ahead_log_state OWNER TO hived_group;

-- generic protection for tables in hive schema
-- 1. hived_group allow to edit every table in hive schema
-- 2. hive_applications_group can ready every table in hive schema
-- 3. hive_applications_group can modify hafd.contexts, hafd.registered_tables, hafd.triggers, hafd.state_providers_registered
GRANT ALL ON SCHEMA hive to hived_group, hive_applications_group;
GRANT ALL ON ALL SEQUENCES IN SCHEMA hive TO hived_group, hive_applications_group;
GRANT ALL ON  ALL TABLES IN SCHEMA hive TO hived_group;
GRANT SELECT ON ALL TABLES IN SCHEMA hive TO hive_applications_group;
GRANT ALL ON SCHEMA hafd to hived_group, hive_applications_group;
GRANT ALL ON ALL SEQUENCES IN SCHEMA hafd TO hived_group, hive_applications_group;
GRANT ALL ON  ALL TABLES IN SCHEMA hafd TO hived_group;
GRANT SELECT ON ALL TABLES IN SCHEMA hafd TO hive_applications_group;
GRANT ALL ON hafd.contexts TO hive_applications_group;
GRANT ALL ON hafd.contexts_attachment TO hive_applications_group;
GRANT ALL ON hafd.registered_tables TO hive_applications_group;
GRANT ALL ON hafd.triggers TO hive_applications_group;
GRANT ALL ON hafd.state_providers_registered TO hive_applications_group;
GRANT ALL ON hafd.vacuum_requests TO hive_applications_group;
GRANT ALL ON hafd.applications TO hive_applications_group;
GRANT ALL ON hafd.application_dependencies TO hive_applications_group;
GRANT INSERT ON hafd.operation_stage_attaches TO hive_applications_group;
-- row-level security does not apply to TRUNCATE, and no App API call needs an
-- application role to truncate, reference or add a trigger on a control table
REVOKE TRUNCATE, REFERENCES, TRIGGER
    ON hafd.contexts, hafd.contexts_attachment, hafd.registered_tables, hafd.triggers,
       hafd.state_providers_registered, hafd.vacuum_requests, hafd.applications, hafd.application_dependencies
    FROM hive_applications_group;

-- protect an application rows aginst other applications
REVOKE UPDATE( is_forking, owner ) ON hafd.contexts FROM GROUP hive_applications_group;
ALTER TABLE hafd.contexts ENABLE ROW LEVEL SECURITY;

REVOKE UPDATE( owner ) ON hafd.contexts_attachment FROM GROUP hive_applications_group;
ALTER TABLE hafd.contexts_attachment ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS dp_hive_context ON hafd.contexts CASCADE;
CREATE POLICY dp_hive_context ON hafd.contexts FOR INSERT WITH CHECK ( current_user = owner );

DROP POLICY IF EXISTS dp_hive_contexts_attachment ON hafd.contexts_attachment CASCADE;
CREATE POLICY dp_hive_contexts_attachment ON hafd.contexts_attachment FOR INSERT WITH CHECK ( current_user = owner );

DROP POLICY IF EXISTS sp_hived_hive_context ON hafd.contexts CASCADE;
CREATE POLICY sp_hived_hive_context ON hafd.contexts FOR SELECT TO hived_group USING( TRUE );

DROP POLICY IF EXISTS sp_hived_hive_contexts_attachment ON hafd.contexts_attachment CASCADE;
CREATE POLICY sp_hived_hive_contexts_attachment ON hafd.contexts_attachment FOR SELECT TO hived_group USING( TRUE );

DROP POLICY IF EXISTS sp_applications_hive_context ON hafd.contexts CASCADE;
CREATE POLICY sp_applications_hive_context ON hafd.contexts FOR SELECT TO hive_applications_group USING( TRUE );

DROP POLICY IF EXISTS sp_applications_hive_contexts_attachment ON hafd.contexts_attachment CASCADE;
CREATE POLICY sp_applications_hive_contexts_attachment ON hafd.contexts_attachment FOR SELECT TO hive_applications_group USING( TRUE );

DROP POLICY IF EXISTS sp_applications_update_hive_context ON hafd.contexts CASCADE;
CREATE POLICY sp_applications_update_hive_context ON hafd.contexts FOR UPDATE TO hive_applications_group USING( TRUE ) WITH CHECK( hive.can_impersonate(current_user, owner) ) ;

DROP POLICY IF EXISTS sp_applications_update_hive_contexts_attachment ON hafd.contexts_attachment CASCADE;
CREATE POLICY sp_applications_update_hive_contexts_attachment ON hafd.contexts_attachment FOR UPDATE TO hive_applications_group USING( TRUE ) WITH CHECK( hive.can_impersonate(current_user, owner) ) ;

DROP POLICY IF EXISTS sp_applications_delete_hive_context ON hafd.contexts CASCADE;
CREATE POLICY sp_applications_delete_hive_context ON hafd.contexts FOR DELETE TO hive_applications_group USING( hive.can_impersonate(current_user, owner) );

DROP POLICY IF EXISTS sp_applications_delete_hive_contexts_attachment ON hafd.contexts_attachment CASCADE;
CREATE POLICY sp_applications_delete_hive_contexts_attachment ON hafd.contexts_attachment FOR DELETE TO hive_applications_group USING( hive.can_impersonate(current_user, owner) );

DROP POLICY IF EXISTS sp_applications_hive_state_providers ON hafd.state_providers_registered CASCADE;
CREATE POLICY sp_applications_hive_state_providers ON hafd.state_providers_registered FOR SELECT TO hive_applications_group USING( hive.can_impersonate(current_user, owner) );

-- application registry (issue #341): everyone in hive_applications_group may read it
-- (dependency gating needs other applications' rows), only the owner (or a role that
-- can impersonate the owner) may register/modify/unregister; haf_maintainer may
-- pause/resume any application.
REVOKE UPDATE( owner ) ON hafd.applications FROM GROUP hive_applications_group;
ALTER TABLE hafd.applications ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS dp_hive_applications ON hafd.applications CASCADE;
CREATE POLICY dp_hive_applications ON hafd.applications FOR INSERT WITH CHECK ( current_user = owner );
DROP POLICY IF EXISTS sp_applications_hive_applications ON hafd.applications CASCADE;
CREATE POLICY sp_applications_hive_applications ON hafd.applications FOR SELECT TO hive_applications_group, haf_maintainer USING( TRUE );
DROP POLICY IF EXISTS sp_applications_update_hive_applications ON hafd.applications CASCADE;
CREATE POLICY sp_applications_update_hive_applications ON hafd.applications FOR UPDATE TO hive_applications_group USING( TRUE ) WITH CHECK( hive.can_impersonate(current_user, owner) );
DROP POLICY IF EXISTS sp_maintainer_update_hive_applications ON hafd.applications CASCADE;
CREATE POLICY sp_maintainer_update_hive_applications ON hafd.applications FOR UPDATE TO haf_maintainer USING( TRUE ) WITH CHECK( TRUE );
DROP POLICY IF EXISTS sp_applications_delete_hive_applications ON hafd.applications CASCADE;
CREATE POLICY sp_applications_delete_hive_applications ON hafd.applications FOR DELETE TO hive_applications_group USING( hive.can_impersonate(current_user, owner) );

ALTER TABLE hafd.application_dependencies ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS sp_applications_hive_application_dependencies ON hafd.application_dependencies CASCADE;
CREATE POLICY sp_applications_hive_application_dependencies ON hafd.application_dependencies FOR SELECT TO hive_applications_group, haf_maintainer USING( TRUE );
DROP POLICY IF EXISTS mp_applications_hive_application_dependencies ON hafd.application_dependencies CASCADE;
CREATE POLICY mp_applications_hive_application_dependencies ON hafd.application_dependencies FOR ALL TO hive_applications_group
    USING( EXISTS( SELECT 1 FROM hafd.applications a WHERE a.name = application AND hive.can_impersonate(current_user, a.owner) ) )
    WITH CHECK( EXISTS( SELECT 1 FROM hafd.applications a WHERE a.name = application AND hive.can_impersonate(current_user, a.owner) ) );

ALTER TABLE hafd.registered_tables ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS policy_hive_registered_tables ON hafd.registered_tables CASCADE;
CREATE POLICY policy_hive_registered_tables ON hafd.registered_tables FOR ALL USING ( hive.can_impersonate(current_user, owner) );

ALTER TABLE hafd.triggers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS policy_hive_triggers ON hafd.triggers CASCADE;
CREATE POLICY policy_hive_triggers ON hafd.triggers FOR ALL USING ( hive.can_impersonate(current_user, owner) );

ALTER TABLE hafd.state_providers_registered ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS dp_state_providers_registered ON hafd.state_providers_registered CASCADE;
CREATE POLICY dp_state_providers_registered ON hafd.state_providers_registered FOR ALL USING ( hive.can_impersonate(current_user, owner) );


-- protect api
-- 1. only hived_group and hive_applications_group can invoke functions from hive schema
-- 2. hived_group can use only hived_api
-- 3. hive_applications_group can use every functions from hive schema except hived_api
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA hive FROM PUBLIC;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA hive TO hive_applications_group;
-- the context views call them, and anyone the context's owner lets read them (an API role) needs to
GRANT EXECUTE ON FUNCTION
      hive.context_view_horizon_min_block( TEXT )
    , hive.context_view_horizon_irreversible_block( TEXT )
    , hive.context_view_horizon_current_block_num( TEXT )
    , hive.context_view_horizon_fork_id( TEXT )
    , hive.context_view_horizon_reversible_range( TEXT )
TO PUBLIC;

GRANT EXECUTE ON FUNCTION
      hive.back_from_fork( INT )
    , hive.push_block( hafd.blocks, hafd.transactions[], hafd.transactions_multisig[], hafd.operations[], hafd.accounts[], hafd.account_operations[], hafd.applied_hardforks[] )
    , hive.set_irreversible( INT )
    , hive.end_massive_sync( INTEGER )
    , hive.disable_indexes_of_irreversible( _policy TEXT )
    , hive.enable_indexes_of_irreversible()
    , hive.request_freeze_of_irreversible()
    , hive.massive_sync_vacuums()
    , hive.share_update_exclusive_lock_holders( _table REGCLASS )
    , hive.alter_table_unless_locked( _table REGCLASS, _alter TEXT, _lock_timeout INTERVAL )
    , hive.disable_insert_autovacuum_of_irreversible( _lock_timeout INTERVAL )
    , hive.restore_insert_autovacuum_of_irreversible( _lock_timeout INTERVAL )
    , hive.app_request_table_vacuum( _schema_name TEXT, _table_name TEXT, _min_interval INTERVAL, _kind TEXT )
    , hive.save_and_drop_indexes_constraints( in _schema TEXT, in _table TEXT, in _keep_monotonic BOOLEAN )
    , hive.default_massive_sync_index_class( _table_name TEXT, _index_constraint_name TEXT )
    , hive.massive_sync_index_status( _massive_sync_class TEXT, _keep_monotonic BOOLEAN )
    , hive.save_and_drop_foreign_keys( in _table_schema TEXT, in _table_name TEXT )
    , hive.missing_account_operations_cluster_index()
    , hive.restore_account_operations_cluster_index()
    , hive.cluster_account_operations()
    , hive.recluster_account_operations_if_index_dropped()
    , hive.account_operations_reorder_method()
    , hive.account_operations_copyback_method()
    , hive.account_operations_reorder_space_suffices()
    , hive.drop_account_operations_reorder_tables()
    , hive.is_account_operations_partitioned()
    , hive.account_operations_keeps_foreign_keys( _server_version_num INTEGER )
    , hive.account_operations_leaves()
    , hive.account_operations_pages()
    , hive.account_operations_partition_index_name( _partition REGCLASS, _index_constraint_name TEXT )
    , hive.account_operations_partition_index_commands( _partition REGCLASS, _index_constraint_name TEXT, _command TEXT, _concurrently BOOLEAN )
    , hive.is_account_operations_partition_index_built( _partition REGCLASS, _index_constraint_name TEXT )
    , hive.restore_account_operations_partition_indexes( _index_constraint_name TEXT, _command TEXT )
    , hive.are_account_operations_partition_indexes_built( _index_constraint_name TEXT )
    , hive.is_account_operations_partition_index_ready( _index_constraint_name TEXT )
    , hive.restore_next_account_operations_partition_index()
    , hive.prepare_account_operations_reorder( in _pages_per_step INTEGER, in _copy BOOLEAN )
    , hive.create_account_operations_range_table( in _arg BIGINT )
    , hive.do_account_operations_reorder_step( in _kind TEXT )
    , hive.truncate_account_operations_for_copyback( in _pages BIGINT )
    , hive.check_account_operations_copyback( in _copied BIGINT )
    , hive.finish_account_operations_reorder( in _pages BIGINT )
    , hive.account_operations_copyback_state()
    , hive.lift_account_operations_copy_timeouts()
    , hive.start_account_operations_copyback()
    , hive.is_account_operations_range_sorted( in _sorted_table TEXT )
    , hive.end_account_operations_copyback( in _copied BIGINT )
    , hive.start_account_operations_range_copy()
    , hive.end_account_operations_range_copy( in _arg BIGINT, in _copied BIGINT )
    , hive.attach_account_operations_ranges()
    , hive.account_operations_partition_inserts( _partition REGCLASS )
    , hive.record_account_operations_partition_order( _partition REGCLASS, _inserted BIGINT, _rows BIGINT )
    , hive.track_account_operations_partitions()
    , hive.account_operations_partition_tails()
    , hive.account_operations_partitions_to_cluster( _min_tail_percent FLOAT8, _min_tail_rows BIGINT )
    , hive.cluster_account_operations_partition( _partition REGCLASS, _lock_timeout INTERVAL )
    , hive.irreversible_head_age()
    , hive.split_account_operations_partition( _partition REGCLASS, _parts INTEGER )
    , hive.index_restore_lock_key( in _table_name TEXT )
    , hive.index_build_lock_key( in _table_name TEXT, in _index_constraint_name TEXT )
    , hive.index_build_samples( in _table_name TEXT )
    , hive.account_operations_cluster_index_lock_key()
    , hive.is_advisory_lock_granted( in _key BIGINT )
    , hive.is_account_operations_cluster_index_building()
    , hive.is_account_operations_reorder_running()
    , hive.is_account_operations_copyback_running()
    , hive.index_builds_beside_account_operations_reorder( in _table_name TEXT )
    , hive.index_builds_beside_account_operations_copyback()
    , hive.claim_index_build_slot( in _table_name TEXT )
    , hive.claim_partial_index_build_slot( in _table_name TEXT )
    , hive.index_restore_helpers( in _table_name TEXT, in _cores INTEGER )
    , hive.is_index_restore_ready( in _table_name TEXT, in _index_constraint_name TEXT )
    , hive.index_restore_class( in _command TEXT )
    , hive.index_restore_predicate( in _command TEXT )
    , hive.index_restore_cost( in _command TEXT )
    , hive.index_restore_group( in _table_name TEXT, in _command TEXT )
    , hive.index_restore_group_cost( in _table_name TEXT, in _class INTEGER, in _group TEXT )
    , hive.index_restore_rank( in _table_name TEXT, in _command TEXT )
    , hive.index_restore_order( in _table_name TEXT, in _command TEXT )
    , hive.restore_next_index( in _table_name TEXT )
    , hive.restore_not_null_constraints( in _table_name TEXT )
    , hive.reset_interrupted_index_restores( in _table_name TEXT )
    , hive.restore_index( in _command TEXT )
    , hive.restore_indexes( in _table_name TEXT )
    , hive.restore_foreign_keys( in _table_name TEXT )
    , hive.copy_blocks_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_transactions_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_operations_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_signatures_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_accounts_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_account_operations_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_applied_hardforks_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.remove_obsolete_reversible_data( _new_irreversible_block INT )
    , hive.remove_unecessary_events( _new_irreversible_block INT )
    , hive.register_table( _table_schema TEXT,  _table_name TEXT, _context_name TEXT ) -- needs to alter tables when indexes are disabled
    , hive.chceck_constrains( _table_schema TEXT,  _table_name TEXT )
    , hive.register_state_provider_tables( _context hafd.context_name )
    , hive.app_state_providers_update( _first_block hafd.blocks.num%TYPE, _last_block hafd.blocks.num%TYPE, _context hafd.context_name )
    , hive.app_state_provider_import( _state_provider hafd.state_providers, _context hafd.context_name )
    , hive.connect( _git_sha TEXT, _block_num hafd.blocks.num%TYPE, _first_block hafd.blocks.num%TYPE, _pruning integer, _lite_mode boolean, _lite_schema boolean )
    , hive.push_block_lite( hafd.blocks, hafd.transactions[], hafd.transactions_multisig[], hafd.operations[], hafd.accounts[], hafd.account_operations[], hafd.applied_hardforks[] )
    , hive.enable_lite_schema()
    , hive.is_pruning_enabled()
    , hive.is_lite_mode()
    , hive.is_lite_schema()
    , hive.recreate_head_block_views_lite()
    , hive.wait_for_contexts( _tail_size INTEGER )
    , hive.prune_blocks_data( _tail_size INTEGER )
    , hive.remove_inconsistent_irreversible_data()
    , hive.disable_indexes_of_reversible()
    , hive.enable_indexes_of_reversible()
    , hive.set_irreversible_dirty()
    , hive.set_irreversible_not_dirty()
    , hive.is_irreversible_dirty()
    , hive.is_interrupted_massive_sync()
    , hive.disable_fk_of_irreversible()
    , hive.enable_fk_of_irreversible()
    , hive.save_and_drop_constraints( in _table_schema TEXT, in _table_name TEXT, in _keep_monotonic BOOLEAN )
    , hive.get_block_header( _block_num INT )
    , hive.get_block( _block_num INT, _include_virtual BOOLEAN)
    , hive.get_block_range( _starting_block_num INT, _count INT )
    , hive.get_block_header_json( _block_num INT )
    , hive.get_block_json( _block_num INT, _include_virtual BOOLEAN )
    , hive.get_block_range_json( _starting_block_num INT, _count INT )
    , hive.get_block_from_views( _block_num_start INT, _block_count INT, _include_virtual BOOLEAN)
    , hive.build_block_json(previous BYTEA, "timestamp" TIMESTAMP, witness VARCHAR, transaction_merkle_root BYTEA, extensions jsonb, witness_signature BYTEA, transactions hive.transaction_type[], block_id BYTEA, signing_key TEXT, transaction_ids BYTEA[])
    , hive.transactions_to_json(transactions hive.transaction_type[])

    , hafd._operation_bin_in(bytea)
    , hafd._operation_bin_in_internal(internal)
    , hafd._operation_in(cstring)
    , hafd._operation_out(hafd.operation)
    , hafd._operation_bin_in_internal(internal)
    , hafd._operation_bin_in(bytea)
    , hafd._operation_bin_out(hafd.operation)
    , hafd._operation_eq(hafd.operation, hafd.operation)
    , hafd._operation_ne(hafd.operation, hafd.operation)
    , hafd._operation_gt(hafd.operation, hafd.operation)
    , hafd._operation_ge(hafd.operation, hafd.operation)
    , hafd._operation_lt(hafd.operation, hafd.operation)
    , hafd._operation_le(hafd.operation, hafd.operation)
    , hafd._operation_cmp(hafd.operation, hafd.operation)
    , hafd._operation_to_jsonb(hafd.operation)
    , hafd._operation_from_jsonb(jsonb)
    , hafd.operation_to_jsontext(hafd.operation)
    , hafd.operation_from_jsontext(TEXT)
    , hive.all_indexes_have_status(_status hafd.index_status)
    , hive.are_any_indexes_missing()
    , hive.finalizing_contexts( _head_distance INTEGER )
    , hive.missing_index_builds( _head_distance INTEGER, _max_deferral INTERVAL )
    , hive.concurrent_index_build_commands( _table_name TEXT, _index_constraint_name TEXT, _command TEXT )
    , hive.massive_sync_contexts()
    , hive.massive_sync_pacing_contexts()
    , hive.operation_stage_chunk_of( _block_num INTEGER )
    , hive.operation_stage_op_types()
    , hive.operation_stage_consumer_contexts()
    , hive.operation_stage_front( _lookahead_blocks INTEGER )
    , hive.operation_stage_chunk_estimate()
    , hive.operation_stage_consumers( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _ignored TEXT[], _margin_blocks INTEGER )
    , hive.operation_stage_leads( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _margin_blocks INTEGER )
    , hive.operation_stage_next_chunk( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _ignored TEXT[], _margin_blocks INTEGER )
    , hive.operation_stage_create_chunk( _first_block INTEGER )
    , hive.operation_stage_register_chunk( _first_block INTEGER, _row_count BIGINT )
    , hive.operation_stage_release( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _lock_timeout INTERVAL, _all BOOLEAN, _ignored TEXT[], _margin_blocks INTEGER )
    , hive.operation_stage_hold_key()
    , hive.operation_stage_hold( _current_block_num INTEGER )
    , hive.operation_stage_take_coverage()
    , hive.are_indexes_restored()
    , hive.are_fk_dropped()
    , hive.check_owner( _context hafd.context_name, _context_owner TEXT )
    , hive.can_impersonate(_role_to_check IN TEXT, _required_role IN TEXT)
    , hive.unreachable_event_id()
    , hive.max_block_num()
    , hive.max_fork_id()
    , hive.initialize_extension_data()
    , hive.ignore_registered_table_edition( pg_ddl_command )
    , hive.get_wal_sequence_number()
    , hive.update_wal_sequence_number(_new_sequence_number INTEGER)
    , hive.update_wal_sequence_number(_new_sequence_number INTEGER)
    , hafd.operation_id( _block_num INTEGER, _pos INTEGER )
    , hafd.operation_id_to_pos( _id hafd.operations.id%TYPE )
    , hafd.operation_id_to_block_num( _id hafd.operations.id%TYPE )
    , hafd.operation_id_to_pos( _id hafd.operations.id%TYPE )
    , hafd.operation_id_to_block_num( _id hafd.operations.id%TYPE )
    , hive.reanalyze_indexes_with_expressions()
TO hived_group;

--- Required permissions to execute all callees of app_check_contexts_synchronized
GRANT EXECUTE ON FUNCTION
      hive.app_context_detach(_contexts hive.contexts_group)
    , hive.app_context_detach( _context hafd.context_name )
    , hive.context_detach
    , hive.create_all_irreversible_blocks_view
    , hive.create_all_irreversible_transactions_view
    , hive.create_all_irreversible_operations_view
    , hive.create_all_irreversible_operations_view_extended
    , hive.create_all_irreversible_signatures_view
    , hive.create_all_irreversible_accounts_view
    , hive.create_all_irreversible_account_operations_view
    , hive.create_all_irreversible_applied_hardforks_view
    , hive.context_back_from_fork
    , hive.back_from_fork_one_table
    , hive.remove_obsolete_operations
    , hive.detach_table
    , hive.app_check_contexts_synchronized(_contexts hive.contexts_group)
    , hive.set_sync_state( _new_state hafd.sync_state )
    , hive.get_sync_state()
    , hive.get_vacuum_full_prune_commands(schema_name TEXT)
    , hive.get_vacuum_periodic_commands()
    , hive.contexts_compaction_gate_key()
    , hive.contexts_heap_pages()
    , hive.is_contexts_compaction_needed( _threshold_pages BIGINT )
TO hived_group;

GRANT EXECUTE ON PROCEDURE
      hive.proc_restore_indexes( in _table_name TEXT )
    , hive.proc_help_restore_indexes( in _table_name TEXT )
    , hive.proc_do_account_operations_reorder_steps( in _kind TEXT )
    , hive.proc_stage_and_sort_account_operations( in _pages_per_step INTEGER )
    , hive.proc_reorder_account_operations( in _pages_per_step INTEGER )
TO hived_group;

GRANT USAGE ON SCHEMA hive to haf_maintainer;
GRANT EXECUTE ON PROCEDURE hive.proc_perform_dead_app_contexts_auto_detach( IN _app_timeout INTERVAL ) TO haf_maintainer;
GRANT EXECUTE ON FUNCTION hive.is_instance_ready() TO haf_maintainer;
GRANT ALL ON hafd.contexts TO haf_maintainer;
GRANT ALL ON hafd.applications TO haf_maintainer;
GRANT SELECT ON hafd.application_dependencies TO haf_maintainer;
GRANT EXECUTE ON FUNCTION hive.app_pause( TEXT ) TO haf_maintainer;
GRANT EXECUTE ON FUNCTION hive.app_resume( TEXT ) TO haf_maintainer;
GRANT SELECT ON hafd.contexts_attachment TO haf_maintainer;
GRANT SELECT ON hafd.indexes_constraints TO haf_maintainer;

REVOKE EXECUTE ON FUNCTION
      hive.back_from_fork( INT )
    , hive.push_block( hafd.blocks, hafd.transactions[], hafd.transactions_multisig[], hafd.operations[], hafd.accounts[], hafd.account_operations[], hafd.applied_hardforks[] )
    , hive.set_irreversible( INT )
    , hive.end_massive_sync( INTEGER )
    , hive.copy_blocks_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_transactions_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_operations_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_signatures_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.copy_applied_hardforks_to_irreversible( _head_block_of_irreversible_blocks INT, _new_irreversible_block INT )
    , hive.remove_obsolete_reversible_data( _new_irreversible_block INT )
    , hive.remove_unecessary_events( _new_irreversible_block INT )
    , hive.initialize_extension_data()
    , hive.wait_for_contexts( _tail_size INTEGER )
    , hive.prune_blocks_data( _tail_size INTEGER )
    , hive.operation_stage_next_chunk( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _ignored TEXT[], _margin_blocks INTEGER )
    , hive.operation_stage_create_chunk( _first_block INTEGER )
    , hive.operation_stage_register_chunk( _first_block INTEGER, _row_count BIGINT )
    , hive.operation_stage_release( _cap_bytes BIGINT, _lookahead_blocks INTEGER, _lock_timeout INTERVAL, _all BOOLEAN, _ignored TEXT[], _margin_blocks INTEGER )
    , hive.operation_stage_take_coverage()
FROM hive_applications_group;

REVOKE EXECUTE ON PROCEDURE
      hive.proc_perform_dead_app_contexts_auto_detach( IN _app_timeout INTERVAL )
    , hive.proc_restore_indexes( in _table_name TEXT )
    , hive.proc_help_restore_indexes( in _table_name TEXT )
    , hive.proc_do_account_operations_reorder_steps( in _kind TEXT )
    , hive.proc_stage_and_sort_account_operations( in _pages_per_step INTEGER )
    , hive.proc_reorder_account_operations( in _pages_per_step INTEGER )
FROM hive_applications_group,
     public;
