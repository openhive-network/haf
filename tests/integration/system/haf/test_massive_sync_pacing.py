# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_massive_sync_insert_autovacuum.py does; test_tools exposes no public equivalent.
import subprocess
import threading
import time

import pytest
import sqlalchemy
from sqlalchemy import text
from sqlalchemy.pool import NullPool
from test_tools.__private import paths_to_executables

import test_tools as tt

from haf_local_tools import get_irreversible_block
from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    create_and_run_init_node_with_retry,
)

GENERATED_BLOCKS = 30_000
GENERATE_CHUNK = 1_000
# Fewer irreversible blocks would leave too few replay batches for the lead to exceed the bound below without pacing.
MIN_REPLAYED_BLOCKS = 24_000
MAX_LEAD = 2_000
# The replay flushes every 1000 blocks, and the lead is read against the head committed by hive.end_massive_sync. A
# pause holds back only the batch about to be dispatched: the writers (each one batch in work and 2 queued) and the
# end_massive_sync processor behind them (the same) still commit the 6 batches they hold. One more batch is dispatched
# after the last reading that did not pause, and one can go unchecked: the contexts are read only once a batch has
# been committed since the last reading.
REPLAY_BATCH = 1_000
LEAD_BOUND = MAX_LEAD + 8 * REPLAY_BATCH
# The mock application processes 200 blocks a second, far slower than a replay of empty blocks.
APP_STEP = 100
APP_STEP_INTERVAL_SECONDS = 0.5
REPLAY_TIMEOUT_SECONDS = 300
CONTEXT = "mock_app"
PAUSE_LINE = f"Massive sync pacing pauses block dumping: context {CONTEXT}"
PAUSE_END_LINE = "PROFILE: Massive sync pacing paused block dumping for"
SPREAD_LINE = "PROFILE: Massive sync context spread: "
UNSTARTED_CONTEXT = "unstarted_app"
WAITING_CONTEXT = "waiting_app"
# far past the replayed blocks, as an application registered with a start block HAF has not reached
WAITING_START_BLOCK = 110_000_000
# The generated blocks hold about one operation each, so at this density the operations MAX_LEAD allows span far
# more blocks than are replayed: the chain is sparse throughout.
SPARSE_CHAIN_DENSE_OPS_PER_BLOCK = 100


# test-tools' NodeConfig has no member for the option, so it goes to hived on the command line. The class is built
# with type() because a class statement subclassing test-tools' untyped NodeArguments fails strict type checking.
_NodeArgumentsWithPacing = type(
    "_NodeArgumentsWithPacing",
    (tt.NodeArguments,),
    {
        "__annotations__": {
            "psql_massive_sync_pacing": str | None,
            "psql_massive_sync_pacing_dense_ops_per_block": str | None,
        },
        "psql_massive_sync_pacing": None,
        "psql_massive_sync_pacing_dense_ops_per_block": None,
    },
)


def hived_help() -> str:
    help_text: str = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return help_text


def hived_paces_massive_sync() -> bool:
    """Whether the hived under test paces a massive sync for registered contexts (its psql-massive-sync-pacing option)."""
    return "--psql-massive-sync-pacing" in hived_help()


def hived_paces_by_density() -> bool:
    """Whether the hived under test makes the maximum lead density-aware (psql-massive-sync-pacing-dense-ops-per-block)."""
    return "--psql-massive-sync-pacing-dense-ops-per-block" in hived_help()


def block_lead_arguments() -> tt.NodeArguments | None:
    """Arguments that bound the lead by the blocks alone, which the generated blocks, nearly empty, need to be paced at
    all; none for a hived whose lead is in blocks only anyway."""
    if not hived_paces_by_density():
        return None
    return _NodeArgumentsWithPacing(psql_massive_sync_pacing_dense_ops_per_block="0")


def create_block_log() -> tuple[tt.InitNode, int]:
    """An init node whose block log has at least MIN_REPLAYED_BLOCKS irreversible blocks, and its last irreversible block."""
    init_node = create_and_run_init_node_with_retry()
    for _ in range(GENERATED_BLOCKS // GENERATE_CHUNK):
        init_node.api.debug_node.debug_generate_blocks(
            debug_key=tt.Account("initminer").private_key,
            count=GENERATE_CHUNK,
            skip=0,
            miss_blocks=0,
        )
    stop_block = get_irreversible_block(init_node)
    assert stop_block >= MIN_REPLAYED_BLOCKS, (
        f"only {stop_block} blocks became irreversible"
    )
    return init_node, stop_block


def replay(
    haf_node: HafNode,
    init_node: tt.InitNode,
    stop_block: int,
    arguments: tt.NodeArguments | None = None,
) -> None:
    """Replays init_node's block log up to stop_block, leaving hived in API mode."""
    # The generated blocks are 3 s apart, so the block log's head is hours ahead of the wall clock; on the real
    # clock hived would leave API mode at once, shutting down for a state from the future, before test-tools sees
    # the replay finish. It runs on a clock that starts at that head instead.
    haf_node.run(
        replay_from=init_node.block_log,
        stop_at_block=stop_block,
        wait_for_live=False,
        arguments=arguments,
        time_control=tt.StartTimeControl(start_time="head_block_time"),
        # test-tools counts the replay, paused for the mock application, against the wait for API mode
        timeout=REPLAY_TIMEOUT_SECONDS,
    )


def create_detached_context(conn: sqlalchemy.Connection, context: str) -> None:
    conn.execute(text(f"CREATE SCHEMA {context}"))
    conn.execute(text(f"SELECT hive.app_create_context( '{context}', '{context}' )"))
    # An application runs its massive sync with its context detached. hive.app_context_detach needs the
    # unreachable event that hived inserts only when it initializes the database, so the context is flagged
    # detached directly, and that initialization gives it the unreachable events_id.
    conn.execute(
        text(
            "UPDATE hafd.contexts_attachment SET is_attached = FALSE"
            " WHERE context_id = ( SELECT id FROM hafd.contexts WHERE name = :context )"
        ),
        {"context": context},
    )


def register_mock_app(engine: sqlalchemy.Engine) -> None:
    with engine.connect() as conn:
        create_detached_context(conn, CONTEXT)
        conn.execute(
            text(f"SELECT hive.app_set_massive_sync_pacing( '{CONTEXT}', {MAX_LEAD} )")
        )


def committed_head(conn: sqlalchemy.Connection) -> int:
    head: int = conn.execute(
        text("SELECT COALESCE( MAX( consistent_block ), 0 ) FROM hafd.hive_state")
    ).scalar_one()
    return head


def process_blocks_slowly(
    engine: sqlalchemy.Engine,
    stop_block: int,
    leads: list[int],
    errors: list[Exception],
) -> None:
    """Advances the mock application's context by APP_STEP blocks every APP_STEP_INTERVAL_SECONDS, never past the
    committed head, and records its lead behind that head until the head reaches stop_block."""
    try:
        deadline = time.monotonic() + REPLAY_TIMEOUT_SECONDS
        current_block_num = 0
        with engine.connect() as conn:
            while (head := committed_head(conn)) < stop_block:
                leads.append(head - current_block_num)
                assert time.monotonic() < deadline, (
                    f"the replay did not reach block {stop_block}, it is at {head}"
                )
                current_block_num = min(head, current_block_num + APP_STEP)
                conn.execute(
                    text(
                        "UPDATE hafd.contexts SET current_block_num = :block WHERE name = :context"
                    ),
                    {"block": current_block_num, "context": CONTEXT},
                )
                time.sleep(APP_STEP_INTERVAL_SECONDS)
            leads.append(head - current_block_num)
    except Exception as error:  # handed to the test's thread, which re-raises it
        errors.append(error)


def wait_for_committed_head(engine: sqlalchemy.Engine, stop_block: int) -> None:
    deadline = time.monotonic() + REPLAY_TIMEOUT_SECONDS
    with engine.connect() as conn:
        while (head := committed_head(conn)) < stop_block:
            assert time.monotonic() < deadline, (
                f"the replay did not reach block {stop_block}, it is at {head}"
            )
            time.sleep(1)


def test_massive_sync_waits_for_a_registered_context(haf_node: HafNode) -> None:
    """
    A context registered with a maximum lead, whose application processes blocks far slower than hived replays them,
    makes the replay pause and resume: the committed head never runs more than the maximum lead (plus the batches
    already handed to the writers) ahead of it, and the replay still completes.
    """
    if not hived_paces_massive_sync():
        pytest.skip(
            "the hived under test predates massive sync pacing (no --psql-massive-sync-pacing option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_app(engine)

    leads: list[int] = []
    errors: list[Exception] = []
    app = threading.Thread(
        target=process_blocks_slowly, args=(engine, stop_block, leads, errors)
    )
    app.start()

    # WHEN
    try:
        replay(haf_node, init_node, stop_block, arguments=block_lead_arguments())
    finally:
        app.join()
    if errors:
        raise errors[0]

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    assert max(leads) <= LEAD_BOUND, (
        f"the committed head ran {max(leads)} blocks ahead of the registered context"
    )
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert PAUSE_LINE in log, "the replay never paused for the registered context"
    assert PAUSE_END_LINE in log, "a pause never ended"


def test_massive_sync_spread_counts_only_contexts_in_hafs_range(
    haf_node: HafNode,
) -> None:
    """
    The spread line takes its slowest and fastest among the contexts from block 1 to HAF's head: a context still at
    block 0 is listed with its lag but not counted, and one past the head is listed as waiting for its start block,
    with no lag.
    """
    if not hived_paces_massive_sync():
        pytest.skip(
            "the hived under test predates massive sync pacing (no --psql-massive-sync-pacing option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_app(engine)
    with engine.connect() as conn:
        create_detached_context(conn, UNSTARTED_CONTEXT)
        create_detached_context(conn, WAITING_CONTEXT)
        conn.execute(
            text(
                "UPDATE hafd.contexts SET current_block_num = :block WHERE name = :context"
            ),
            {"block": WAITING_START_BLOCK - 1, "context": WAITING_CONTEXT},
        )

    leads: list[int] = []
    errors: list[Exception] = []
    app = threading.Thread(
        target=process_blocks_slowly, args=(engine, stop_block, leads, errors)
    )
    app.start()

    # WHEN
    try:
        replay(haf_node, init_node, stop_block, arguments=block_lead_arguments())
    finally:
        app.join()
    if errors:
        raise errors[0]

    # THEN
    engine.dispose()
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    spread_lines = [line for line in log.splitlines() if SPREAD_LINE in line]
    assert spread_lines, "the replay logged no context spread"
    for line in spread_lines:
        headline, _, listed = line.partition(" contexts not live: ")
        assert UNSTARTED_CONTEXT not in headline and WAITING_CONTEXT not in headline, (
            f"the spread counts a context outside HAF's range: {line}"
        )
        # the mock application's context is at block 0 too until it processes its first blocks
        assert " at block 0 not counted)" in headline, line
        assert f"{UNSTARTED_CONTEXT} at 0 (lag " in listed, line
        assert (
            f"1 waiting for their start block: {WAITING_CONTEXT} (starts at {WAITING_START_BLOCK})"
            in listed
        ), line
        assert "(lag -" not in listed, line
    assert any(f"blocks between {CONTEXT} at block" in line for line in spread_lines), (
        f"no spread line counts the syncing context {CONTEXT}"
    )


def test_massive_sync_does_not_hold_a_context_in_a_sparse_chain(
    haf_node: HafNode,
) -> None:
    """
    Where the chain holds fewer operations per block than psql-massive-sync-pacing-dense-ops-per-block, a context may
    trail by more blocks than its maximum lead, as many as hold the operations that lead allows: the slow application
    that the block-only lead pauses for does not pause a replay of nearly empty blocks, and the spread line reports its
    lead and maximum lead in blocks and operations.
    """
    if not hived_paces_by_density():
        pytest.skip(
            "the hived under test bounds the lead in blocks only (no --psql-massive-sync-pacing-dense-ops-per-block option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_app(engine)

    leads: list[int] = []
    errors: list[Exception] = []
    app = threading.Thread(
        target=process_blocks_slowly, args=(engine, stop_block, leads, errors)
    )
    app.start()

    # WHEN
    try:
        replay(
            haf_node,
            init_node,
            stop_block,
            arguments=_NodeArgumentsWithPacing(
                psql_massive_sync_pacing_dense_ops_per_block=str(
                    SPARSE_CHAIN_DENSE_OPS_PER_BLOCK
                )
            ),
        )
    finally:
        app.join()
    if errors:
        raise errors[0]

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    assert max(leads) > LEAD_BOUND, (
        f"the committed head ran at most {max(leads)} blocks ahead of the registered context, as with a block-only lead"
    )
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert PAUSE_LINE not in log, "the replay paused for the context in a sparse chain"
    max_lead = f"max lead {MAX_LEAD} blocks or {MAX_LEAD * SPARSE_CHAIN_DENSE_OPS_PER_BLOCK} operations"
    assert any(
        SPREAD_LINE in line and f"{CONTEXT} at " in line and max_lead in line
        for line in log.splitlines()
    ), f"no spread line reports the context's {max_lead}"


def test_massive_sync_pacing_off_ignores_registrations(haf_node: HafNode) -> None:
    """With psql-massive-sync-pacing off, a registered context that never advances does not hold the replay back."""
    if not hived_paces_massive_sync():
        pytest.skip(
            "the hived under test predates massive sync pacing (no --psql-massive-sync-pacing option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_app(engine)

    # WHEN
    replay(
        haf_node,
        init_node,
        stop_block,
        arguments=_NodeArgumentsWithPacing(psql_massive_sync_pacing="false"),
    )
    wait_for_committed_head(engine, stop_block)

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "Massive sync pacing" not in log, (
        "hived paced the replay with psql-massive-sync-pacing off"
    )
