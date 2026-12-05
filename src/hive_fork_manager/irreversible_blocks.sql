CREATE DOMAIN hafd.vest_amount AS NUMERIC NOT NULL;
CREATE DOMAIN hafd.hive_amount AS NUMERIC NOT NULL;
CREATE DOMAIN hafd.hbd_amount AS NUMERIC NOT NULL;
--- Interest rate (in BPS - basis points)
CREATE DOMAIN hafd.interest_rate AS INT4 NOT NULL;

CREATE TABLE IF NOT EXISTS hafd.blocks (
       num integer NOT NULL,
       hash bytea NOT NULL,
       prev bytea NOT NULL,
       created_at timestamp without time zone NOT NULL,
       producer_account_id INTEGER NOT NULL,
       transaction_merkle_root bytea NOT NULL,
       extensions jsonb DEFAULT NULL,
       witness_signature bytea NOT NULL,
       signing_key text NOT NULL,

       --- Data specific to parts of blockchain DGPO 

       hbd_interest_rate hafd.interest_rate,

       total_vesting_fund_hive hafd.hive_amount,
       total_vesting_shares hafd.vest_amount,

       total_reward_fund_hive hafd.hive_amount,
       
       virtual_supply hafd.hive_amount,
       current_supply hafd.hive_amount,

       current_hbd_supply hafd.hbd_amount,
       dhf_interval_ledger hafd.hbd_amount,

       CONSTRAINT pk_hive_blocks PRIMARY KEY( num )
);
SELECT pg_catalog.pg_extension_config_dump('hafd.blocks', '');

CREATE STATISTICS IF NOT EXISTS blocks_num_hash_prev_dependency_stats (dependencies) ON num, hash, prev, created_at FROM hafd.blocks;

CREATE TYPE hafd.sync_state AS ENUM (
    'START', 'WAIT', 'REINDEX_WAIT', 'REINDEX', 'P2P', 'LIVE'
);


CREATE TABLE IF NOT EXISTS hafd.hive_state (
      id integer,
      consistent_block integer,
      is_dirty bool NOT NULL,
      state hafd.sync_state NOT NULL DEFAULT 'START',
      pruning integer NOT NULL DEFAULT 0,
      lite_mode boolean NOT NULL DEFAULT FALSE,
      lite_schema boolean NOT NULL DEFAULT FALSE,
      CONSTRAINT pk_irreversible_data PRIMARY KEY ( id )
);

-- We use ADD CONSTRAINT with ALTER TABLE followed by NOT VALID because the NOT VALID option isn't documented
-- or supported within CREATE TABLE, and thus, seems not to work there.
-- This applies to the following tables as well.
ALTER TABLE hafd.hive_state ADD CONSTRAINT fk_1_hive_irreversible_data FOREIGN KEY (consistent_block) REFERENCES hafd.blocks (num) NOT VALID;
-- as for hafd.contexts: skipping truncation keeps hived's periodic vacuum from waiting on apps' locks
ALTER TABLE hafd.hive_state SET ( vacuum_truncate = false );
SELECT pg_catalog.pg_extension_config_dump('hafd.hive_state', '');

CREATE TABLE IF NOT EXISTS hafd.transactions (
    block_num integer NOT NULL,
    trx_in_block smallint NOT NULL,
    trx_hash bytea NOT NULL,
    ref_block_num integer NOT NULL,
    ref_block_prefix bigint NOT NULL,
    expiration timestamp without time zone NOT NULL,
    signature bytea DEFAULT NULL,
    rc_cost bigint DEFAULT NULL, -- RC cost of the transaction set during block evaluation, NULL for blocks evaluated before HF20
    CONSTRAINT pk_hive_transactions PRIMARY KEY ( trx_hash )
);
ALTER TABLE hafd.transactions ADD CONSTRAINT fk_1_hive_transactions FOREIGN KEY (block_num) REFERENCES hafd.blocks (num) NOT VALID;
SELECT pg_catalog.pg_extension_config_dump('hafd.transactions', '');
CREATE STATISTICS IF NOT EXISTS transactions_ref_block_dependency_stats (dependencies) ON ref_block_num, ref_block_prefix FROM hafd.transactions;


CREATE TABLE IF NOT EXISTS hafd.transactions_multisig (
    trx_hash bytea NOT NULL,
    signature bytea NOT NULL,
    CONSTRAINT pk_hive_transactions_multisig PRIMARY KEY ( trx_hash, signature )
);
ALTER TABLE hafd.transactions_multisig ADD CONSTRAINT fk_1_hive_transactions_multisig FOREIGN KEY (trx_hash) REFERENCES hafd.transactions (trx_hash) NOT VALID;
SELECT pg_catalog.pg_extension_config_dump('hafd.transactions_multisig', '');

CREATE TABLE IF NOT EXISTS hafd.operation_types (
    id smallint NOT NULL,
    name text NOT NULL,
    is_virtual boolean NOT NULL,
    CONSTRAINT pk_hive_operation_types PRIMARY KEY (id),
    CONSTRAINT uq_hive_operation_types UNIQUE (name)
);
SELECT pg_catalog.pg_extension_config_dump('hafd.operation_types', '');

CREATE TABLE IF NOT EXISTS hafd.custom_json_types (
    id SMALLINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    custom_json_id VARCHAR(32) NOT NULL UNIQUE
);
SELECT pg_catalog.pg_extension_config_dump('hafd.custom_json_types', '');
CREATE STATISTICS IF NOT EXISTS operation_types_id_name_dependency_stats (dependencies) ON id, name FROM hafd.operation_types;

CREATE TABLE IF NOT EXISTS hafd.operations (
    -- id is encoded || 32b blocknum | 32b seq ||
    id bigint not null,
    trx_in_block smallint NOT NULL,
    op_type_id smallint NOT NULL,
    op_pos integer NOT NULL,
    body_value JSONB DEFAULT NULL,
    custom_json_type_id SMALLINT DEFAULT NULL,
    CONSTRAINT pk_hive_operations PRIMARY KEY ( id )
);

SELECT pg_catalog.pg_extension_config_dump('hafd.operations', '');

CREATE TABLE IF NOT EXISTS hafd.applied_hardforks (
    hardfork_num smallint NOT NULL,
    block_num integer NOT NULL,
    hardfork_vop_id bigint NOT NULL,
    CONSTRAINT pk_hive_applied_hardforks PRIMARY KEY (hardfork_num)
);
ALTER TABLE hafd.applied_hardforks ADD CONSTRAINT fk_1_hive_applied_hardforks FOREIGN KEY (hardfork_vop_id) REFERENCES hafd.operations(id) NOT VALID;
ALTER TABLE hafd.applied_hardforks ADD CONSTRAINT fk_2_hive_applied_hardforks FOREIGN KEY (block_num) REFERENCES hafd.blocks(num) NOT VALID;
SELECT pg_catalog.pg_extension_config_dump('hafd.applied_hardforks', '');

CREATE STATISTICS IF NOT EXISTS applied_hardforks_hardfork_block_vop_dependency_stats (dependencies) ON hardfork_num, block_num, hardfork_vop_id FROM hafd.applied_hardforks;

CREATE TABLE IF NOT EXISTS hafd.accounts (
      id INTEGER NOT NULL
    , name VARCHAR(16) NOT NULL
    , block_num INTEGER
    , CONSTRAINT pk_hive_accounts_id PRIMARY KEY( id )
    , CONSTRAINT uq_hive_accounst_name UNIQUE ( name )
    
);
ALTER TABLE hafd.accounts ADD CONSTRAINT fk_1_hive_accounts FOREIGN KEY (block_num) REFERENCES hafd.blocks (num) MATCH FULL NOT VALID;
SELECT pg_catalog.pg_extension_config_dump('hafd.accounts', '');

CREATE STATISTICS IF NOT EXISTS accounts_id_name_blocknum_dependency_stats (dependencies) ON id, name, block_num FROM hafd.accounts;

CREATE TABLE IF NOT EXISTS hafd.account_operations
(
      account_id INTEGER NOT NULL --- Identifier of account involved in given operation.
    , transacting_account_id INTEGER NOT NULL --- Identifier of account that performed the operation.
    , account_op_seq_no INTEGER NOT NULL --- Operation sequence number specific to given account.
    , operation_id BIGINT NOT NULL --- Id of operation held in hive_opreations table.
    , op_type_id SMALLINT NOT NULL --- Operation type identifier.
    -- Hopefully not needed anymore, let's find out
    --, CONSTRAINT hive_account_operations_uq2 UNIQUE ( account,operation_id )
) PARTITION BY RANGE ( account_id );
--Partitioned by account_id ranges, so that the reorder of hived's post-replay index restore attaches its sorted
--ranges as partitions instead of copying them back into one table, and builds their indexes in parallel
--(hive.attach_account_operations_ranges). The bounds are chosen per reorder, from a sample of the table, and cover
--every account_id. The default partition holds the rows until the first reorder, and stays empty after it.
--A database created before the table was partitioned keeps its plain table, which is reordered by copy-back.
CREATE TABLE IF NOT EXISTS hafd.account_operations_default PARTITION OF hafd.account_operations DEFAULT;
--Each index of a partition is named after the table's index it is attached to (hive.account_operations_partition_index_name).
CREATE UNIQUE INDEX hive_account_operations_uq1_default ON hafd.account_operations_default ( account_id, account_op_seq_no ) INCLUDE ( op_type_id );
ALTER TABLE hafd.account_operations_default ADD CONSTRAINT hive_account_operations_uq1_default UNIQUE USING INDEX hive_account_operations_uq1_default;
-- op_type_id is included so a type-filtered, newest-first walk of an account's history is an index-only scan
ALTER TABLE hafd.account_operations ADD CONSTRAINT hive_account_operations_uq1 UNIQUE( account_id, account_op_seq_no ) INCLUDE( op_type_id );
--Below PostgreSQL 18 a partitioned table takes no NOT VALID foreign key, and a validated one would be checked by a scan of
--the whole table each time it is added again, so there the table has none (hive.account_operations_keeps_foreign_keys)
DO $$
BEGIN
  IF current_setting( 'server_version_num' )::INTEGER >= 180000 THEN
    ALTER TABLE hafd.account_operations ADD CONSTRAINT hive_account_operations_fk_1 FOREIGN KEY (account_id) REFERENCES hafd.accounts(id) NOT VALID;
    ALTER TABLE hafd.account_operations ADD CONSTRAINT hive_account_operations_fk_2 FOREIGN KEY (operation_id) REFERENCES hafd.operations(id) NOT VALID;
    ALTER TABLE hafd.account_operations ADD CONSTRAINT hive_account_operations_fk_3 FOREIGN KEY (transacting_account_id) REFERENCES hafd.accounts(id) NOT VALID;
  END IF;
END
$$;
SELECT pg_catalog.pg_extension_config_dump('hafd.account_operations', '');
SELECT pg_catalog.pg_extension_config_dump('hafd.account_operations_default', '');
--One row per partition of hafd.account_operations: its count of inserted rows (hive.account_operations_partition_inserts)
--and its rows when it was last put in (account_id, account_op_seq_no) order, by the reorder that attached it, by CLUSTER
--or by its split, so that the rows live sync inserted since, its unclustered tail, are the growth of that count
--(hive.account_operations_partition_tails). Keyed by the partition's name in hafd, so that a dump carries it over
--(pg_extension_config_dump in account_operations_partitions.sql, which updates run too).
--Existing installs get it from hive_fork_manager_update_script_generator.sh
CREATE TABLE IF NOT EXISTS hafd.account_operations_clustered_partitions (
      partition_name TEXT NOT NULL
    , inserted_at_order BIGINT NOT NULL
    , ordered_rows BIGINT NOT NULL
    , ordered_at TIMESTAMP WITHOUT TIME ZONE NOT NULL DEFAULT now()
    , CONSTRAINT pk_hive_account_operations_clustered_partitions PRIMARY KEY ( partition_name )
);
--The table is insert-only, so autovacuum reaches it only through the insert threshold.
--At the default scale factor (0.2) that is billions of rows between vacuums on mainnet,
--leaving newly inserted pages out of the visibility map and forcing heap fetches in index-only scans.
--A partitioned table has no storage options: each partition has them, those the reorder attaches copied from the default one.
ALTER TABLE hafd.account_operations_default SET (autovacuum_vacuum_insert_scale_factor = 0.005);
--The same holds for the other large insert-only tables: on a live node the default threshold
--is never reached after a replay, so the pages inserted since stay not-all-visible.
ALTER TABLE hafd.operations SET (autovacuum_vacuum_insert_scale_factor = 0.005);
ALTER TABLE hafd.transactions SET (autovacuum_vacuum_insert_scale_factor = 0.005);
ALTER TABLE hafd.blocks SET (autovacuum_vacuum_insert_scale_factor = 0.005);


CREATE INDEX IF NOT EXISTS hive_applied_hardforks_block_num_idx ON hafd.applied_hardforks ( block_num );

CREATE INDEX IF NOT EXISTS hive_transactions_block_num_trx_in_block_idx ON hafd.transactions ( block_num, trx_in_block );

CREATE INDEX IF NOT EXISTS hive_operations_block_num_id_idx ON hafd.operations USING btree( hafd.operation_id_to_block_num(id), id);
CREATE INDEX IF NOT EXISTS hive_operations_block_num_trx_in_block_idx ON hafd.operations USING btree (hafd.operation_id_to_block_num(id) ASC NULLS LAST, trx_in_block ASC NULLS LAST, op_type_id);
CREATE INDEX IF NOT EXISTS hive_operations_op_type_id_block_num ON hafd.operations (op_type_id, hafd.operation_id_to_block_num(id));

--hafd.account_operations is kept in (account_id, account_op_seq_no) order to speed up get_account_history queries
--(an ordered set of operations of one account): hived's post-replay index restore reorders it, and each partition's
--hive_account_operations_uq1 index is its clustering index. A partitioned table cannot be clustered in a transaction.

--This index is probably only needed for block_explorer queries right now, but maybe useful for other apps,
--so decided to add here rather than as part of hafbe as it isn't huge.
CREATE INDEX IF NOT EXISTS hive_account_operations_account_id_op_type_id_idx_default ON hafd.account_operations_default( account_id, op_type_id );
CREATE INDEX IF NOT EXISTS hive_account_operations_account_id_op_type_id_idx ON hafd.account_operations( account_id, op_type_id );

CREATE INDEX IF NOT EXISTS hive_accounts_block_num_idx ON hafd.accounts USING btree (block_num);

CREATE INDEX IF NOT EXISTS hive_blocks_producer_account_id_idx ON hafd.blocks (producer_account_id);
CREATE INDEX IF NOT EXISTS hive_blocks_created_at_idx ON hafd.blocks USING btree ( created_at );

ALTER TABLE hafd.blocks ADD CONSTRAINT fk_1_hive_blocks FOREIGN KEY (producer_account_id) REFERENCES hafd.accounts (id) NOT VALID DEFERRABLE INITIALLY DEFERRED;

CREATE TABLE hafd.write_ahead_log_state (id SMALLINT NOT NULL UNIQUE CHECK (id = 1), last_sequence_number_committed INTEGER);
COMMENT ON TABLE hafd.write_ahead_log_state IS 'Tracks the sequence numbers in hived''s write-ahead log';
COMMENT ON COLUMN hafd.write_ahead_log_state.id IS 'an id column.  this table will never have more than one row, and its id will be 1.  an empty table is semantically equivalent to a table where the last_sequence_number_committed is NULL';
COMMENT ON COLUMN hafd.write_ahead_log_state.last_sequence_number_committed IS 'The sequence number of the last commited transaction, or NULL if we''re operating in a mode that doesn''t track sequence numbers.  Will always be non-negative';

SELECT pg_catalog.pg_extension_config_dump('hafd.write_ahead_log_state', '');
