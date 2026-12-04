-- The registry of the shared operation stage (operation_stage.sql): one row per chunk, the UNLOGGED table chunk_table
-- holding the staged operations of blocks first_block..last_block, written by hived's stager in the transaction that
-- created and loaded the chunk. UNLOGGED like the chunks, so the crash recovery that empties them empties it too.
-- Existing installs get it from hive_fork_manager_update_script_generator.sh
CREATE UNLOGGED TABLE IF NOT EXISTS hafd.operation_stage_chunks (
    first_block INTEGER NOT NULL,
    last_block INTEGER NOT NULL,
    chunk_table TEXT NOT NULL,
    row_count BIGINT NOT NULL,
    bytes BIGINT NOT NULL,
    -- the chunk's pg_relation_filenode at its load; a TRUNCATE gives it a new one
    filenode OID NOT NULL,
    loaded_at TIMESTAMP WITHOUT TIME ZONE NOT NULL DEFAULT now(),
    CONSTRAINT pk_hive_operation_stage_chunks PRIMARY KEY ( first_block )
);
SELECT pg_catalog.pg_extension_config_dump('hafd.operation_stage_chunks', '');

-- One row per call of hive.app_attach_staged_operations by a consumer of the stage: whether the stage covered the
-- range (covered) or the application read hafd.operations itself. Only inserted, by the applications, so no attach
-- waits for another; hived's stager deletes the rows it counts (hive.operation_stage_take_coverage) and logs them.
-- Existing installs get it from hive_fork_manager_update_script_generator.sh
CREATE UNLOGGED TABLE IF NOT EXISTS hafd.operation_stage_attaches (
    context_name TEXT NOT NULL,
    covered BOOLEAN NOT NULL
);
SELECT pg_catalog.pg_extension_config_dump('hafd.operation_stage_attaches', '');
