import pytest
import test_tools as tt
from test_tools.__private.process.node_config import NodeConfig

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    assert_are_indexes_restored,
    connect_nodes,
    create_and_run_init_node_with_retry,
)

STOP_BLOCK = 25
# Before block 30 (HIVE_START_MINER_VOTING_BLOCK) the testnet's last irreversible block trails the head by 21 blocks.
IRREVERSIBLE_AT_STOP = STOP_BLOCK - 21


@pytest.mark.parametrize("lite_mode", [False, True], ids=["full_mode", "lite_mode"])
def test_restart_after_stop_during_p2p_massive_sync(
    haf_node: HafNode, lite_mode_configs: list[NodeConfig], lite_mode: bool
) -> None:
    """
    hived is stopped in the P2P massive sync with its head above its last irreversible block, to which it returns on
    the next start. The stop writes no block above it, so the next start resumes the sync.
    """
    init_node = create_and_run_init_node_with_retry()
    connect_nodes(init_node, haf_node)
    haf_node.config.psql_index_threshold = 1  # the massive sync drops the indexes
    if lite_mode:
        lite_mode_configs.append(haf_node.config)
    init_node.wait_for_block_with_number(STOP_BLOCK)

    # exit_at_block makes the run blocking: it raises when hived's exit code is not 0. hived ends the massive sync
    # once its head block is less than a minute old, so its clock is ahead to keep it in the sync up to the stop.
    haf_node.run(
        exit_at_block=STOP_BLOCK, time_control=tt.OffsetTimeControl(offset="+10m")
    )

    assert haf_node.query_one("SELECT hive.get_sync_state()::text") == "P2P"
    assert (
        haf_node.query_one("SELECT MAX(num) FROM hafd.blocks") == IRREVERSIBLE_AT_STOP
    )
    for block_of_row in (
        "SELECT MAX(block_num) FROM hafd.accounts",
        "SELECT MAX(hafd.operation_id_to_block_num(id)) FROM hafd.operations",
        "SELECT MAX(hafd.operation_id_to_block_num(operation_id)) FROM hafd.account_operations",
    ):
        assert (haf_node.query_one(block_of_row) or 0) <= IRREVERSIBLE_AT_STOP, (
            block_of_row
        )

    init_node.wait_for_block_with_number(STOP_BLOCK + 3)
    haf_node.run(wait_for_live=True)

    irreversible_block = haf_node.query_one("SELECT MAX(num) FROM hafd.blocks")
    assert irreversible_block > IRREVERSIBLE_AT_STOP
    assert_are_blocks_sync_with_haf_db(haf_node, irreversible_block)
    assert_are_indexes_restored(haf_node)
