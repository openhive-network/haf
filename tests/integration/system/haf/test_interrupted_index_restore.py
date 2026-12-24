import os
import signal
import threading
import time

import sqlalchemy
from sqlalchemy import text
from sqlalchemy.pool import NullPool

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    create_and_run_init_node_with_retry,
    hived_pid,
    prepare_and_send_transactions,
)

RESTORE_START_TIMEOUT_SECONDS = 120
# hived sorts the ranges of hafd.account_operations on libpq connections of its own at the end of the massive sync,
# and reports a cancelled query of theirs without its sqlstate.
HOLD_RANGE_COPY = """
CREATE OR REPLACE FUNCTION hive.start_account_operations_range_copy()
RETURNS TABLE( arg BIGINT, source_query TEXT, target_table TEXT ) LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    PERFORM pg_sleep( 600 );
    RAISE EXCEPTION 'the held range copy was not cancelled';
END
$$;
"""
HELD_RANGE_COPIES = (
    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database()"
    " AND application_name = 'hived_index' AND wait_event = 'PgSleep'"
    " AND query LIKE '%hive.start_account_operations_range_copy()%'"
)


def interrupt_hived_in_range_copy(haf_node: HafNode, errors: list[Exception]) -> None:
    """Sends SIGINT to hived once its index restore is held in the copy of a range."""
    try:
        engine = sqlalchemy.create_engine(
            haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
        )
        deadline = time.monotonic() + RESTORE_START_TIMEOUT_SECONDS
        with engine.connect() as conn:
            while conn.execute(text(HELD_RANGE_COPIES)).scalar_one() == 0:
                assert time.monotonic() < deadline, (
                    "hived never started to copy a range of hafd.account_operations"
                )
                time.sleep(0.2)
        engine.dispose()
        os.kill(hived_pid(haf_node), signal.SIGINT)
    except Exception as error:  # handed to the test's thread, which re-raises it
        errors.append(error)


def test_interrupt_during_index_restore_is_a_clean_stop(haf_node: HafNode) -> None:
    """
    hived gets SIGINT while it restores the indexes at the end of a replay. It cancels the restore's queries itself,
    so their failure is part of the stop and hived exits 0.
    """
    init_node = create_and_run_init_node_with_retry()
    _, transaction_1 = prepare_and_send_transactions(init_node)
    haf_node.config.psql_index_threshold = 1
    haf_node.session.execute(text(HOLD_RANGE_COPY))

    errors: list[Exception] = []
    interrupter = threading.Thread(
        target=interrupt_hived_in_range_copy, args=(haf_node, errors)
    )
    interrupter.start()
    try:
        # exit_at_block makes the run blocking: it raises when hived's exit code is not 0
        haf_node.run(
            replay_from=init_node.block_log, exit_at_block=transaction_1["block_num"]
        )
    finally:
        interrupter.join()
    if errors:
        raise errors[0]

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert (
        "CALL hive.proc_restore_indexes( 'hafd.account_operations' );' execution failed: "
        "The copy of hafd.account_operations failed" in log
    )
    assert "canceling statement due to user request" in log
    assert "failed while hived was already stopping" in log
