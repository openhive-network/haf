import re
import subprocess

import pytest
from sqlalchemy_utils import create_database, drop_database

import test_tools as tt

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    create_and_run_init_node_with_retry,
    prepare_and_send_transactions,
)

REFUSAL_MESSAGE = re.compile(
    r"The HAF database holds no block, but the hived chain state is at head block (\d+)"
)


def hived_log(haf_node: HafNode) -> str:
    log: str = (haf_node.directory / "stderr.log").read_text(errors="replace")
    return log


def replay_to(haf_node: HafNode, init_node: tt.InitNode, block_num: int) -> None:
    haf_node.run(
        replay_from=init_node.block_log,
        stop_at_block=block_num,
        wait_for_live=False,
    )


def replay_then_recreate_database(
    haf_node: HafNode, init_node: tt.InitNode, stop_block: int
) -> None:
    """Leaves hived's chain state at stop_block over a new, empty HAF database."""
    replay_to(haf_node, init_node, stop_block)
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    haf_node.close()

    drop_database(haf_node.database_url)
    create_database(haf_node.database_url, template="haf_block_log")


def test_restart_mid_chain_into_empty_database_is_refused(haf_node: HafNode) -> None:
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    state_head = transaction_0["block_num"]

    replay_then_recreate_database(haf_node, init_node, state_head)

    # exit_at_block makes the run blocking: a start the check did not refuse replays to it and exits 0
    with pytest.raises(tt.exceptions.FailedToStartExecutableError) as refused:
        haf_node.run(
            replay_from=init_node.block_log,
            exit_at_block=transaction_1["block_num"],
        )
    process_error = refused.value.__cause__
    assert isinstance(process_error, subprocess.CalledProcessError)
    assert process_error.returncode == 255

    log = hived_log(haf_node)
    assert f"Resume of replaying. Last applied block: {state_head}" in log
    refusal = REFUSAL_MESSAGE.search(log)
    assert refusal is not None, (
        "hived did not refuse to dump mid-chain into the empty database"
    )
    assert int(refusal.group(1)) == state_head
    refusal_line = log[refusal.start() :].splitlines()[0]
    assert "--force-replay" in refusal_line
    assert f"--psql-first-block={state_head + 1}" in refusal_line

    assert haf_node.query_one("SELECT COUNT(*) FROM hafd.blocks") == 0
    assert haf_node.query_one("SELECT COUNT(*) FROM hafd.accounts") == 0


def test_restart_mid_chain_with_psql_first_block_dumps_all_accounts(
    haf_node: HafNode,
) -> None:
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    state_head = transaction_0["block_num"]
    final_block = transaction_1["block_num"]

    replay_then_recreate_database(haf_node, init_node, state_head)

    haf_node.config.psql_first_block = state_head + 1
    replay_to(haf_node, init_node, final_block)
    haf_node.wait_for_transaction_in_database(transaction_1)

    assert REFUSAL_MESSAGE.search(hived_log(haf_node)) is None
    assert haf_node.query_one("SELECT MIN(num) FROM hafd.blocks") == state_head + 1
    assert haf_node.query_one("SELECT MAX(num) FROM hafd.blocks") == final_block
    # alice was created at or below the state head, so only all_accounts_dumper can have written her
    accounts = set(haf_node.query_col("SELECT name FROM hafd.accounts"))
    assert {"initminer", "alice", "bob"} <= accounts
