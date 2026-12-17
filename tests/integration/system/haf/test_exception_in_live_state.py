import subprocess

import sqlalchemy

import pytest
import test_tools as tt
from beekeepy.exceptions import FailedToStartExecutableError

from haf_local_tools.system.haf import (
    connect_nodes,
    create_and_run_init_node_with_retry,
    get_truncated_block_log,
    prepare_and_send_transactions,
)

# hive::plugins::sql_serializer::SYNC_FAILED_EXIT_CODE
SYNC_FAILED_EXIT_CODE = 90


def test_exception_in_live_state(haf_node):
    """
    Check that an exception raised in LIVE state is handled correctly.
    The node should catch the exception, stop all the workers and exit with HAF's sync failure code.
    """
    # generate some operations to be synchronised to
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)

    # Alter operations table so that worker thread raises an exception when storing data in it
    session = haf_node.session
    session.execute(sqlalchemy.text('ALTER TABLE hafd.operations ADD CONSTRAINT check_length CHECK (octet_length(body_value::text) <= 21)'))
    connect_nodes(init_node, haf_node)
    haf_node.config.psql_index_threshold = 1
    haf_node.config.psql_livesync_threshold=4294967295

    with pytest.raises(FailedToStartExecutableError) as failed:
        haf_node.run(
                wait_for_live=True,
                explicit_blocking=True
        )
    process_error = failed.value.__cause__
    assert isinstance(process_error, subprocess.CalledProcessError)
    assert process_error.returncode == SYNC_FAILED_EXIT_CODE

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    # in LIVE state the data reaches the database through the write-ahead log processor
    assert "Write-ahead log processor detected SQL error" in log
    assert "check_length" in log
