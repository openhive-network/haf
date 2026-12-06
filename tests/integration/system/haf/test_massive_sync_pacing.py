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
RELEASE_LINE = "Massive sync pacing ends: HAF's head "
# the committed head at which the release test's pacing ends, well before the end of the replay
RELEASE_HEAD = 10_000
NOT_PACED_LINE = f"Massive sync pacing does not pace context {CONTEXT}: "
STALLED_LINE = f"{NOT_PACED_LINE}it has not moved for "
# how long the stopped application's context may go without moving, far shorter than the replay pauses for it
STALL_TIME_SECONDS = 5


# test-tools' NodeConfig has no member for the option, so it goes to hived on the command line. The class is built
# with type() because a class statement subclassing test-tools' untyped NodeArguments fails strict type checking.
_NodeArgumentsWithPacing = type(
    "_NodeArgumentsWithPacing",
    (tt.NodeArguments,),
    {
        "__annotations__": {
            "psql_massive_sync_pacing": str | None,
            "psql_massive_sync_pacing_dense_ops_per_block": str | None,
            "psql_massive_sync_pacing_release_distance": str | None,
            "psql_massive_sync_pacing_stall_time": str | None,
            "psql_massive_sync_pacing_mode": str | None,
        },
        "psql_massive_sync_pacing": None,
        "psql_massive_sync_pacing_dense_ops_per_block": None,
        "psql_massive_sync_pacing_release_distance": None,
        "psql_massive_sync_pacing_stall_time": None,
        "psql_massive_sync_pacing_mode": None,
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


def hived_releases_pacing() -> bool:
    """Whether the hived under test ends pacing near the end of a massive sync (psql-massive-sync-pacing-release-distance)."""
    return "--psql-massive-sync-pacing-release-distance" in hived_help()


def hived_skips_stalled_contexts() -> bool:
    """Whether the hived under test stops pacing a context that does not move (psql-massive-sync-pacing-stall-time)."""
    return "--psql-massive-sync-pacing-stall-time" in hived_help()


def head_mode() -> str | None:
    """The pacing mode these tests' bounds assume, which measures the lead against the head, not the default spread
    mode; none for a hived that has no other mode (no psql-massive-sync-pacing-mode)."""
    return "head" if "--psql-massive-sync-pacing-mode" in hived_help() else None


def pause_durations(log: str) -> list[float]:
    """The seconds of each pause, from its PROFILE line."""
    return [
        float(line.partition(PAUSE_END_LINE)[2].split(" s,", 1)[0])
        for line in log.splitlines()
        if PAUSE_END_LINE in line
    ]


def pacing_to_the_end() -> str | None:
    """The release distance that paces the whole replay, which is far shorter than the default distance; none for a
    hived that paces to the end anyway."""
    return "0" if hived_releases_pacing() else None


def block_lead_arguments(
    release_distance: str | None = None,
) -> tt.NodeArguments | None:
    """Arguments that bound the lead by the blocks alone, which the generated blocks, nearly empty, need to be paced at
    all, and pace the whole replay unless release_distance is given; none for a hived that does both anyway."""
    if not hived_paces_by_density():
        return None
    return _NodeArgumentsWithPacing(
        psql_massive_sync_pacing_dense_ops_per_block="0",
        psql_massive_sync_pacing_release_distance=release_distance
        or pacing_to_the_end(),
        psql_massive_sync_pacing_mode=head_mode(),
    )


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
                ),
                psql_massive_sync_pacing_release_distance=pacing_to_the_end(),
                psql_massive_sync_pacing_mode=head_mode(),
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


def test_massive_sync_pacing_ends_near_the_end_of_the_replay(
    haf_node: HafNode,
) -> None:
    """
    Pacing ends once the committed head is within psql-massive-sync-pacing-release-distance of the replay's last
    block: the replay pauses for the slow application before, and afterwards runs to its end, leaving the application
    behind.
    """
    if not hived_releases_pacing():
        pytest.skip(
            "the hived under test paces to the end of a massive sync (no --psql-massive-sync-pacing-release-distance option)"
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
            arguments=block_lead_arguments(
                release_distance=str(stop_block - RELEASE_HEAD)
            ),
        )
    finally:
        app.join()
    if errors:
        raise errors[0]

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    before_release, released, after_release = log.partition(RELEASE_LINE)
    assert released, "pacing never ended"
    release_head = int(after_release.split(" ", 1)[0])
    assert RELEASE_HEAD <= release_head < stop_block, (
        f"pacing ended at HAF's head {release_head}, not from {RELEASE_HEAD}"
    )
    assert f"of block {stop_block}, where this massive sync ends" in after_release, (
        "pacing did not end measured from the replay's last block"
    )
    assert PAUSE_LINE in before_release, (
        "the replay never paused for the registered context before pacing ended"
    )
    assert PAUSE_LINE not in after_release, "the replay paused after pacing ended"
    assert max(leads) > LEAD_BOUND, (
        f"the committed head ran at most {max(leads)} blocks ahead of the registered context after pacing ended"
    )


def test_massive_sync_does_not_wait_for_a_context_restoring_its_indexes(
    haf_node: HafNode,
) -> None:
    """
    A registered context in a massive stage after its first, which applications enter near the head to restore their
    indexes (hivemind's MASSIVE_WITH_INDEXES), processes no blocks: a replay does not pause for it, though it never
    advances.
    """
    if not hived_releases_pacing():
        pytest.skip(
            "the hived under test paces contexts restoring their indexes (no --psql-massive-sync-pacing-release-distance option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_app(engine)
    with engine.connect() as conn:
        conn.execute(
            text(
                "UPDATE hafd.contexts"
                " SET stages = ARRAY[ hive.stage( 'MASSIVE_WITHOUT_INDEXES', 3000000, 1000 ), hive.stage( 'MASSIVE_WITH_INDEXES', 2000000, 1000 ), hafd.live_stage() ]"
                "   , loop.current_stage = hive.stage( 'MASSIVE_WITH_INDEXES', 2000000, 1000 )"
                " WHERE name = :context"
            ),
            {"context": CONTEXT},
        )

    # WHEN
    replay(haf_node, init_node, stop_block, arguments=block_lead_arguments())
    wait_for_committed_head(engine, stop_block)

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert f"{NOT_PACED_LINE}at block 0, in its stage MASSIVE_WITH_INDEXES" in log, (
        "hived did not report that it does not pace the context restoring its indexes"
    )
    assert PAUSE_LINE not in log, (
        "the replay paused for a context restoring its indexes"
    )


def test_massive_sync_does_not_wait_for_a_stopped_application(
    haf_node: HafNode,
) -> None:
    """
    A registered context whose application never runs stays at block 0 in no stage, which processing_blocks counts as
    processing: the replay pauses for it only until it has not moved for psql-massive-sync-pacing-stall-time, then
    runs to its end without pausing again, long before psql-massive-sync-pacing-max-pause.
    """
    if not hived_skips_stalled_contexts():
        pytest.skip(
            "the hived under test paces a context that does not move (no --psql-massive-sync-pacing-stall-time option)"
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
        arguments=_NodeArgumentsWithPacing(
            psql_massive_sync_pacing_dense_ops_per_block="0",
            psql_massive_sync_pacing_release_distance="0",
            psql_massive_sync_pacing_stall_time=str(STALL_TIME_SECONDS),
            psql_massive_sync_pacing_mode=head_mode(),
        ),
    )
    wait_for_committed_head(engine, stop_block)

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    before_stall, stalled, after_stall = log.partition(STALLED_LINE)
    assert stalled, (
        "hived did not report that it does not pace the stopped application's context"
    )
    assert "s, at block 0, " in after_stall.splitlines()[0], (
        f"the stopped context is not reported at block 0: {after_stall.splitlines()[0]}"
    )
    assert PAUSE_LINE in before_stall, (
        "the replay never paused for the context before hived stopped pacing it"
    )
    assert PAUSE_LINE not in after_stall, (
        "the replay paused for the context after hived stopped pacing it"
    )
    # the stall clock starts at the context's first reading, at most a poll before a pause does
    durations = pause_durations(log)
    assert all(t <= STALL_TIME_SECONDS + 5 for t in durations), (
        f"a pause outlived the stall time: {durations}"
    )
