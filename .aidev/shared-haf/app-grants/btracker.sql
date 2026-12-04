-- balance_tracker's per-database grants for its tavern-mock gate step
-- (balance_tracker#168), applied by serve.sh as postgres in haf_template on
-- every start (idempotent), so every clone carries them. The step loads CI's
-- mock data as balance_tracker's tests/mocks/install_mock_data.sh does, which
-- writes these hafd tables, owned by hived_group, through no SECURITY DEFINER
-- path, beyond the hafd.blocks, hafd.operations and hafd.hive_state writes
-- app-grants/hafbe.sql grants; the consumer holds no grant option on them, so
-- nobody in a clone could grant this. They reach only the per-run clones made
-- from haf_template, never haf_block_log or any other database.

grant insert on hafd.custom_json_types, hafd.accounts, hafd.applied_hardforks to haf_shared_consumer;

-- custom_json_types.id is an identity column; accounts.id and
-- applied_hardforks have no sequence. The sequence is looked up rather than
-- named, as its name is postgres' choice.
select format('grant usage on sequence %s to haf_shared_consumer', pg_get_serial_sequence('hafd.custom_json_types', 'id'))
\gexec
