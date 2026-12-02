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

GENERATED_BLOCKS = 10_000
GENERATE_CHUNK = 1_000
# Fewer irreversible blocks would leave too few replay batches for the lead to exceed the bound below without pacing.
MIN_REPLAYED_BLOCKS = 8_000
MAX_LEAD = 2_000
# The replay flushes every 1000 blocks; the lead is read against the head committed by hive.end_massive_sync, whose
# processor queues up to 3 batches behind the writers, so the head can pass the maximum lead by that many batches more.
REPLAY_BATCH = 1_000
LEAD_BOUND = MAX_LEAD + 4 * REPLAY_BATCH
# The mock application processes 200 blocks a second, far slower than a replay of empty blocks.
APP_STEP = 100
APP_STEP_INTERVAL_SECONDS = 0.5
REPLAY_TIMEOUT_SECONDS = 300
CONTEXT = "mock_app"
PAUSE_LINE = f"Massive sync pacing pauses block dumping: context {CONTEXT}"
PAUSE_END_LINE = "PROFILE: Massive sync pacing paused block dumping for"


def hived_paces_massive_sync() -> bool:
    """Whether the hived under test paces a massive sync for registered contexts (its psql-massive-sync-pacing option)."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "--psql-massive-sync-pacing" in help_text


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


def register_mock_app(engine: sqlalchemy.Engine) -> None:
    with engine.connect() as conn:
        conn.execute(text(f"CREATE SCHEMA {CONTEXT}"))
        conn.execute(
            text(f"SELECT hive.app_create_context( '{CONTEXT}', '{CONTEXT}' )")
        )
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
        haf_node.run(
            replay_from=init_node.block_log,
            stop_at_block=stop_block,
            wait_for_live=False,
        )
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
    haf_node.config.psql_massive_sync_pacing = False

    # WHEN
    haf_node.run(
        replay_from=init_node.block_log, stop_at_block=stop_block, wait_for_live=False
    )
    wait_for_committed_head(engine, stop_block)

    # THEN
    engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "Massive sync pacing" not in log, (
        "hived paced the replay with psql-massive-sync-pacing off"
    )
