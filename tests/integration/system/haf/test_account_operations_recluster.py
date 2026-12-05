# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_massive_sync_vacuum_span.py does; test_tools exposes no public equivalent.
import re
import subprocess
import time
from datetime import timedelta

import pytest
from test_tools.__private import paths_to_executables
from test_tools.__private.node import Node
from test_tools.__private.user_handles.get_implementation import get_implementation

import test_tools as tt

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    connect_nodes,
    create_and_run_init_node_with_retry,
    get_truncated_block_log,
    prepare_and_send_transactions,
)

# hived polls every 10 seconds once it is in live sync; the tail needs a few irreversible blocks before
RECLUSTER_TIMEOUT_SECONDS = 180
CLUSTERING_LINE = re.compile(
    r"Clustering (hafd\.account_operations_\S+): (\d+) rows inserted since it was ordered"
)
CLUSTERED_LINE = re.compile(r"Clustered (hafd\.account_operations_\S+) in ")
CLUSTERED_STALL = re.compile(
    r"Clustered hafd\.account_operations_\S+ in \S+ s: (\d+) rows, (\d+) ms waiting for its lock; "
    r"HAF's irreversible head was (\d+) s old at its start and (\d+) s at its end"
)


# test-tools' NodeConfig has no member for the options, so they go to hived on the command line. The class is built
# with type() because a class statement subclassing test-tools' untyped NodeArguments fails strict type checking.
_NodeArgumentsWithRecluster = type(
    "_NodeArgumentsWithRecluster",
    (tt.NodeArguments,),
    {
        "__annotations__": {
            "psql_account_operations_recluster_threads": str | None,
            "psql_account_operations_recluster_tail_percent": str | None,
            "psql_account_operations_recluster_min_tail_rows": str | None,
            "psql_account_operations_recluster_max_lag": str | None,
        },
        "psql_account_operations_recluster_threads": None,
        "psql_account_operations_recluster_tail_percent": None,
        "psql_account_operations_recluster_min_tail_rows": None,
        "psql_account_operations_recluster_max_lag": None,
    },
)


def hived_reclusters_account_operations() -> bool:
    """Whether the hived under test re-clusters partitions of hafd.account_operations while live."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "--psql-account-operations-recluster-threads" in help_text


def wait_for_recluster(haf_node: HafNode) -> tuple[str, int]:
    """The partition hived clustered and the tail it logged it with, once it logged the CLUSTER's end."""
    deadline = time.monotonic() + RECLUSTER_TIMEOUT_SECONDS
    while True:
        log = (haf_node.directory / "stderr.log").read_text(errors="replace")
        started = CLUSTERING_LINE.findall(log)
        clustered = CLUSTERED_LINE.findall(log)
        if started and clustered:
            partition, tail = started[0]
            assert clustered[0] == partition, (
                f"hived clustered {clustered[0]}, having started {partition}"
            )
            return partition, int(tail)
        assert time.monotonic() < deadline, (
            f"hived re-clustered no partition of hafd.account_operations; it started {started}"
        )
        time.sleep(1)


def test_live_sync_reclusters_account_operations_partitions(haf_node: HafNode) -> None:
    """
    With the thresholds at one row, hived's live sync re-clusters the partition of hafd.account_operations the
    blocks it syncs live append rows to, one at a time with psql-account-operations-recluster-threads 1, and the
    partition is left in (account_id, account_op_seq_no) order with no tail, its rows still read by account.
    """
    if not hived_reclusters_account_operations():
        pytest.skip(
            "the hived under test predates the re-clustering of hafd.account_operations (no --psql-account-operations-recluster-threads)"
        )
    # GIVEN
    init_node = create_and_run_init_node_with_retry()
    haf_node.config.psql_index_threshold = 10
    transaction_0, _ = prepare_and_send_transactions(init_node)

    node_impl = get_implementation(init_node, Node)
    with node_impl.update_settings() as settings:
        settings.close_timeout = timedelta(seconds=30)
    init_node.close()
    block_log = get_truncated_block_log(init_node, transaction_0["block_num"] + 1)

    init_node.run()
    connect_nodes(init_node, haf_node)

    # WHEN
    haf_node.run(
        replay_from=block_log,
        wait_for_live=True,
        arguments=_NodeArgumentsWithRecluster(
            psql_account_operations_recluster_threads="1",
            psql_account_operations_recluster_tail_percent="0",
            psql_account_operations_recluster_min_tail_rows="1",
            # the test checks the CLUSTER, not hived's back-off from it
            psql_account_operations_recluster_max_lag="1000000000",
        ),
    )
    partition, tail = wait_for_recluster(haf_node)

    # THEN
    tt.logger.info(f"hived clustered {partition} with a tail of {tail} rows")
    assert tail >= 1
    partitions = [
        name
        for (name,) in haf_node.query_all(
            "SELECT inhrelid::regclass::text FROM pg_inherits WHERE inhparent = 'hafd.account_operations'::regclass"
        )
    ]
    assert partition in partitions, (
        f"{partition} is no partition of hafd.account_operations: {partitions}"
    )

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    running = [
        int(n)
        for n in re.findall(
            r"; (\d+) of at most 1 CLUSTERs of hafd\.account_operations partitions running",
            log,
        )
    ]
    assert running and all(n == 1 for n in running), (
        f"more CLUSTERs ran at once than psql-account-operations-recluster-threads: {running}"
    )
    stalls = CLUSTERED_STALL.findall(log)
    assert stalls, "hived logged no rows, lock wait and irreversible lag of the CLUSTER"
    rows, lock_wait_ms, _, _ = (int(n) for n in stalls[0])
    assert rows > 0 and lock_wait_ms < 1000, (
        f"the CLUSTER logged {rows} rows and a lock wait of {lock_wait_ms} ms"
    )

    ordered_at, ordered_rows = haf_node.query_row(
        "SELECT ordered_at, ordered_rows FROM hive.account_operations_partition_tails() WHERE relid = (:p)::regclass",
        p=partition,
    )
    assert ordered_at is not None and ordered_rows > 0, (
        "the clustered partition was not recorded as ordered"
    )
    rows_of_initminer = haf_node.query_one(
        "SELECT count(*) FROM hafd.account_operations ao JOIN hafd.accounts a ON a.id = ao.account_id WHERE a.name = 'initminer'"
    )
    assert rows_of_initminer > 0, (
        "the history of initminer cannot be read after the CLUSTER"
    )
