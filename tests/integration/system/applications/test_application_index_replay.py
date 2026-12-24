import test_tools as tt

from haf_local_tools import create_app
from haf_local_tools.haf_node.monolithic_workaround import apply_block_log_type_to_monolithic_workaround
from haf_local_tools.haf_node.fixtures import haf_node
from haf_local_tools.system.haf import (connect_nodes, assert_index_does_not_exist, get_truncated_block_log, register_index_dependency)

import time

from sqlalchemy.sql import text

def test_application_index_replay(haf_node):
    tt.logger.info(f'Start test_application_index_replay')

    # GIVEN
    init_node = tt.InitNode()
    apply_block_log_type_to_monolithic_workaround(init_node)
    init_node.run()

    haf_node.config.psql_index_threshold = 1

    # WHEN
    connect_nodes(init_node, haf_node)
    init_node.wait_for_block_with_number(25)
    init_node.wait_for_irreversible_block(2)
    # Replayed, not synced over P2P: a replay moves hived's last irreversible block to the block it stops at. After
    # a P2P sync to block 2 it is still 0, and the stop writes no block.
    # Truncated, because hived refuses to sync on with a block log ahead of its state.
    haf_node.run(
        replay_from=get_truncated_block_log(init_node, 2),
        exit_at_block=2,
    )
    session = haf_node.session
    assert haf_node.query_one("SELECT MAX(num) FROM hafd.blocks") == 2
    create_app(session, "application")

    session.execute(text("CREATE EXTENSION IF NOT EXISTS btree_gin"))

    register_index_dependency(haf_node, 'application',
            r"CREATE INDEX IF NOT EXISTS hive_operations_vote_author_permlink ON hafd.operations USING gin"
            r"("
            r"    jsonb_extract_path_text(body_value, 'value', 'author'),"
            r"    jsonb_extract_path_text(body_value, 'value', 'permlink')"
            r")"
            r"WHERE op_type_id = 0")
    session.commit()

    assert_index_does_not_exist(session, 'hafd', 'operations', 'hive_operations_vote_author_permlink')

    # Synced over P2P: the run exits still in the massive sync, while a replay to its stop block ends with the restore
    # of all missing indexes, the registered ones included. The stop writes the irreversible blocks only: at block 26
    # the testnet's last irreversible block is 5, as it trails the head by 21 blocks before block 30.
    # hived ends the massive sync once its head block is less than a minute old, so its clock is ahead to keep it there.
    haf_node.run(
        exit_at_block=26,
        time_control=tt.OffsetTimeControl(offset="+10m"),
    )

    # THEN
    assert haf_node.query_one("SELECT hive.get_sync_state()::text") == "P2P"
    assert haf_node.query_one("SELECT MAX(num) FROM hafd.blocks") == 5
    assert_index_does_not_exist(session, 'hafd', 'operations', 'hive_operations_vote_author_permlink')
