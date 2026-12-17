import subprocess

import pytest
import sqlalchemy

import test_tools as tt

from haf_local_tools.system.haf import (
    create_and_run_init_node_with_retry,
    get_truncated_block_log,
    prepare_and_send_transactions,
)

# hive::plugins::sql_serializer::SYNC_FAILED_EXIT_CODE
SYNC_FAILED_EXIT_CODE = 90


def test_exception_in_reindex_state(haf_node):
    """
    Check that an exception raised during replay in worker thread is handled correctly.
    The node should catch the exception, stop all the workers and exit with HAF's sync failure code.
    """
    # generate some operations to be replayed
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    init_node.close()
    block_log = get_truncated_block_log(init_node, transaction_0["block_num"] + 1)

    # Alter operations table so that worker thread raises an exception when storing data in it
    session = haf_node.session
    session.execute(sqlalchemy.text('ALTER TABLE hafd.operations ADD CONSTRAINT check_length CHECK (octet_length(body_value::text) <= 21)'))
    # exit_at_block makes the run blocking: a replay that did not fail would exit 0 at that block
    with pytest.raises(tt.exceptions.FailedToStartExecutableError) as failed:
        haf_node.run(
            replay_from=block_log,
            exit_at_block=30,
        )
    process_error = failed.value.__cause__
    assert isinstance(process_error, subprocess.CalledProcessError)
    assert process_error.returncode == SYNC_FAILED_EXIT_CODE

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "HAF is stopping synchronization" in log
