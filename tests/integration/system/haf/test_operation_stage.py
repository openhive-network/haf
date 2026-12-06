# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_massive_sync_pacing.py does; test_tools exposes no public equivalent.
import subprocess
import threading
import time
from collections.abc import Callable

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
# Two whole 10,000-block chunks of the stage below the replay's last block.
MIN_REPLAYED_BLOCKS = 24_000
# Three whole chunks, so that a consumer moved past the first one in live gets a new one within its lookahead.
LIVE_GENERATED_BLOCKS = 40_000
LIVE_MIN_REPLAYED_BLOCKS = 30_000
# The mock consumer is paced, so the replay waits for it and the stager loads chunks while it still reads them. The
# generated blocks hold about one operation each, so the lead is bounded by the blocks alone: a density-aware lead of
# MAX_LEAD blocks would allow more operations than are replayed, and the replay would finish before the stager loaded
# a chunk the consumer still reads.
MAX_LEAD = 2_000
APP_STEP = 100
APP_STEP_INTERVAL_SECONDS = 0.5
REPLAY_TIMEOUT_SECONDS = 300
# the stager steps every 2 s
STAGE_TIMEOUT_SECONDS = 120
CONTEXT = "mock_app"
START_LINE = "The operation stage starts"
LOAD_LINE = "PROFILE: The operation stage loaded hafd.operation_stage_chunk_"
STOP_LINE = "The operation stage stops: no context consumes it"
LIVE_LINE = "PROFILE: Entering LIVE sync"
PAUSE_LINE = f"Massive sync pacing pauses block dumping: context {CONTEXT}"


# test-tools' NodeConfig has no member for the option, so it goes to hived on the command line. The class is built
# with type() because a class statement subclassing test-tools' untyped NodeArguments fails strict type checking.
_NodeArgumentsWithPacing = type(
    "_NodeArgumentsWithPacing",
    (tt.NodeArguments,),
    {
        "__annotations__": {
            "psql_massive_sync_pacing_dense_ops_per_block": str | None,
            "psql_massive_sync_pacing_release_distance": str | None,
            "psql_massive_sync_pacing_mode": str | None,
        },
        "psql_massive_sync_pacing_dense_ops_per_block": None,
        "psql_massive_sync_pacing_release_distance": None,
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


def hived_stages_operations() -> bool:
    """Whether the hived under test runs the operation stage (its psql-operation-stage option)."""
    return "--psql-operation-stage" in hived_help()


def block_lead_arguments() -> tt.NodeArguments | None:
    """Arguments that bound the lead by the blocks alone, against the head (not the default spread mode), and pace the
    whole replay, which is far shorter than the default release distance; none for a hived that does all anyway."""
    help_text = hived_help()
    dense_ops_per_block = (
        "0" if "--psql-massive-sync-pacing-dense-ops-per-block" in help_text else None
    )
    release_distance = (
        "0" if "--psql-massive-sync-pacing-release-distance" in help_text else None
    )
    mode = "head" if "--psql-massive-sync-pacing-mode" in help_text else None
    if dense_ops_per_block is None and release_distance is None and mode is None:
        return None
    return _NodeArgumentsWithPacing(
        psql_massive_sync_pacing_dense_ops_per_block=dense_ops_per_block,
        psql_massive_sync_pacing_release_distance=release_distance,
        psql_massive_sync_pacing_mode=mode,
    )


def create_block_log(
    generated_blocks: int = GENERATED_BLOCKS,
    min_replayed_blocks: int = MIN_REPLAYED_BLOCKS,
) -> tuple[tt.InitNode, int]:
    """An init node whose block log has generated_blocks blocks, at least min_replayed_blocks of them irreversible, and
    its last irreversible block."""
    init_node = create_and_run_init_node_with_retry()
    for _ in range(generated_blocks // GENERATE_CHUNK):
        init_node.api.debug_node.debug_generate_blocks(
            debug_key=tt.Account("initminer").private_key,
            count=GENERATE_CHUNK,
            skip=0,
            miss_blocks=0,
        )
    stop_block = get_irreversible_block(init_node)
    assert stop_block >= min_replayed_blocks, (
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
    # clock hived would leave API mode at once. It runs on a clock that starts at that head instead.
    haf_node.run(
        replay_from=init_node.block_log,
        stop_at_block=stop_block,
        wait_for_live=False,
        arguments=arguments,
        time_control=tt.StartTimeControl(start_time="head_block_time"),
        # test-tools counts the replay, paused for the mock application, against the wait for API mode
        timeout=REPLAY_TIMEOUT_SECONDS,
    )


def register_mock_consumer(engine: sqlalchemy.Engine, max_lead: int | None) -> None:
    """Makes CONTEXT a detached, massive-syncing consumer of the stage at block 0, paced to max_lead unless it is None."""
    with engine.connect() as conn:
        conn.execute(text(f"CREATE SCHEMA {CONTEXT}"))
        conn.execute(
            text(f"SELECT hive.app_create_context( '{CONTEXT}', '{CONTEXT}' )")
        )
        # An application runs its massive sync with its context detached. hive.app_context_detach needs the
        # unreachable event that hived inserts only when it initializes the database, so the context is flagged
        # detached directly, and that initialization gives it the unreachable events_id.
        conn.execute(
            text(
                "UPDATE hafd.contexts_attachment SET is_attached = FALSE"
                " WHERE context_id = ( SELECT id FROM hafd.contexts WHERE name = :context )"
            ),
            {"context": CONTEXT},
        )
        # Nothing is staged yet: the attach falls back, and makes the context a consumer.
        fallback = conn.execute(
            text(
                f"SELECT hive.app_attach_staged_operations( '{CONTEXT}', 1, {APP_STEP} )::TEXT"
            )
        ).scalar_one()
        assert fallback is None, (
            f"operations were attached before hived ran: {fallback}"
        )
        if max_lead is not None:
            conn.execute(
                text(
                    f"SELECT hive.app_set_massive_sync_pacing( '{CONTEXT}', {max_lead} )"
                )
            )


def committed_head(conn: sqlalchemy.Connection) -> int:
    head: int = conn.execute(
        text("SELECT COALESCE( MAX( consistent_block ), 0 ) FROM hafd.hive_state")
    ).scalar_one()
    return head


def staged_first_blocks(engine: sqlalchemy.Engine) -> list[int]:
    with engine.connect() as conn:
        return list(
            conn.execute(
                text(
                    "SELECT first_block FROM hafd.operation_stage_chunks ORDER BY first_block"
                )
            ).scalars()
        )


def set_consumer(engine: sqlalchemy.Engine, assignments: str, **params: int) -> None:
    with engine.connect() as conn:
        conn.execute(
            text(f"UPDATE hafd.contexts SET {assignments} WHERE name = :context"),
            {"context": CONTEXT, **params},
        )


def haf_log(haf_node: HafNode) -> str:
    log: str = (haf_node.directory / "stderr.log").read_text(errors="replace")
    return log


def wait_until(condition: Callable[[], bool], what: str) -> None:
    deadline = time.monotonic() + STAGE_TIMEOUT_SECONDS
    while not condition():
        assert time.monotonic() < deadline, (
            f"{what} did not happen within {STAGE_TIMEOUT_SECONDS} s"
        )
        time.sleep(1)


def wait_until_staged(engine: sqlalchemy.Engine, first_blocks: list[int]) -> None:
    wait_until(
        lambda: staged_first_blocks(engine) == first_blocks,
        f"staging exactly the chunks {first_blocks} (staged: {staged_first_blocks(engine)})",
    )


def chunk_table_count(engine: sqlalchemy.Engine) -> int:
    with engine.connect() as conn:
        count: int = conn.execute(
            text(
                "SELECT count(*) FROM pg_class WHERE relnamespace = 'hafd'::REGNAMESPACE"
                " AND relname LIKE 'operation\\_stage\\_chunk\\_%'"
            )
        ).scalar_one()
        return count


def wait_until_stage_dropped(engine: sqlalchemy.Engine) -> None:
    wait_until(
        lambda: not staged_first_blocks(engine) and chunk_table_count(engine) == 0,
        "dropping every chunk",
    )


def consume_slowly(
    engine: sqlalchemy.Engine,
    stop_block: int,
    staged_reads: list[int],
    errors: list[Exception],
) -> None:
    """Advances the mock consumer by APP_STEP blocks every APP_STEP_INTERVAL_SECONDS, never past the committed head,
    attaching each step's range from the stage; records the rows read from each range the stage covered. engine is
    transactional: a range is attached and read in one transaction, which keeps its chunks from being dropped."""
    try:
        deadline = time.monotonic() + REPLAY_TIMEOUT_SECONDS
        current_block_num = 0
        with engine.connect() as conn:
            while (head := committed_head(conn)) < stop_block:
                assert time.monotonic() < deadline, (
                    f"the replay did not reach block {stop_block}, it is at {head}"
                )
                next_block_num = min(head, current_block_num + APP_STEP)
                if next_block_num > current_block_num:
                    view = conn.execute(
                        text(
                            "SELECT hive.app_attach_staged_operations( :context, :first, :last )::TEXT"
                        ),
                        {
                            "context": CONTEXT,
                            "first": current_block_num + 1,
                            "last": next_block_num,
                        },
                    ).scalar_one()
                    if view is not None:
                        staged_reads.append(
                            conn.execute(
                                text(f"SELECT count(*) FROM {view}")
                            ).scalar_one()
                        )
                    current_block_num = next_block_num
                    conn.execute(
                        text(
                            "UPDATE hafd.contexts SET current_block_num = :block WHERE name = :context"
                        ),
                        {"block": current_block_num, "context": CONTEXT},
                    )
                conn.commit()
                time.sleep(APP_STEP_INTERVAL_SECONDS)
    except Exception as error:  # handed to the test's thread, which re-raises it
        errors.append(error)


def assert_stage_dropped(engine: sqlalchemy.Engine) -> None:
    assert staged_first_blocks(engine) == [], "the registry still lists chunks"
    left = chunk_table_count(engine)
    assert left == 0, f"{left} chunk tables are left"


def test_operation_stage_serves_a_detached_consumer(haf_node: HafNode) -> None:
    """
    With a detached massive-syncing context consuming the operation stage, hived's stager starts, loads the chunks the
    context reads next, which it attaches instead of reading hafd.operations, and drops them all once the context goes
    live.
    """
    if not hived_stages_operations():
        pytest.skip(
            "the hived under test predates the operation stage (no --psql-operation-stage option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    register_mock_consumer(engine, MAX_LEAD)

    staged_reads: list[int] = []
    errors: list[Exception] = []
    consumer_engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool
    )
    app = threading.Thread(
        target=consume_slowly,
        args=(consumer_engine, stop_block, staged_reads, errors),
    )
    app.start()

    # WHEN
    try:
        replay(haf_node, init_node, stop_block, arguments=block_lead_arguments())
    finally:
        app.join()
        consumer_engine.dispose()
    if errors:
        raise errors[0]

    # THEN
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = haf_log(haf_node)
    assert PAUSE_LINE in log, "the replay never waited for the paced consumer"
    assert staged_reads, "the consumer never attached a staged range"
    # every generated block has its producer_reward operation, a staged type
    assert min(staged_reads) > 0, "an attached range of blocks has no operations"
    assert START_LINE in log, "the stager never started"
    assert LOAD_LINE in log, "the stager never loaded a chunk"
    set_consumer(engine, "loop.current_stage = hafd.live_stage()")
    wait_until_stage_dropped(engine)
    wait_until(lambda: STOP_LINE in haf_log(haf_node), "the stager logging its stop")
    engine.dispose()


def test_operation_stage_without_consumers_does_nothing(haf_node: HafNode) -> None:
    """With no context consuming the operation stage, a replay stages nothing and the stager logs nothing."""
    if not hived_stages_operations():
        pytest.skip(
            "the hived under test predates the operation stage (no --psql-operation-stage option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()

    # WHEN
    replay(haf_node, init_node, stop_block)

    # THEN
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = haf_log(haf_node)
    assert "operation stage" not in log, "the stager logged activity without consumers"
    engine = sqlalchemy.create_engine(haf_node.database_url, poolclass=NullPool)
    assert_stage_dropped(engine)
    engine.dispose()


def test_operation_stage_serves_a_consumer_after_hived_goes_live(
    haf_node: HafNode,
) -> None:
    """
    A consumer still in its massive sync when hived enters live sync keeps its chunks, gets new ones staged up to HAF's
    consistent block as it advances, and has them all dropped once it goes live itself.
    """
    if not hived_stages_operations():
        pytest.skip(
            "the hived under test predates the operation stage (no --psql-operation-stage option)"
        )
    # GIVEN
    init_node, stop_block = create_block_log(
        LIVE_GENERATED_BLOCKS, LIVE_MIN_REPLAYED_BLOCKS
    )
    engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    # unpaced, so the replay never waits for the consumer, which stays at block 0
    register_mock_consumer(engine, max_lead=None)
    replay(haf_node, init_node, stop_block)
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    wait_until(lambda: LIVE_LINE in haf_log(haf_node), "hived entering live sync")

    # WHEN hived is live, the consumer, at block 0, has the chunks within its lookahead
    wait_until_staged(engine, [1, 10_001])

    # WHEN it advances past the first chunk
    set_consumer(engine, "current_block_num = :block", block=10_000)

    # THEN the passed chunk is dropped and the next one is loaded, in live
    wait_until_staged(engine, [10_001, 20_001])
    log = haf_log(haf_node)
    live_at = log.index(LIVE_LINE)
    assert log.find(f"{LOAD_LINE}20001 ", live_at) > live_at, (
        "the chunk of blocks 20001..30000 was not loaded in live sync"
    )
    with engine.connect() as conn, conn.begin():
        view = conn.execute(
            text(
                "SELECT hive.app_attach_staged_operations( :context, 10001, 10100 )::TEXT"
            ),
            {"context": CONTEXT},
        ).scalar_one()
        assert view is not None, "a chunk staged in live sync could not be attached"
        # every generated block has its producer_reward operation, a staged type
        rows = conn.execute(text(f"SELECT count(*) FROM {view}")).scalar_one()
        assert rows >= 100, f"blocks 10001..10100 have only {rows} staged operations"

    # WHEN the consumer goes live, THEN every chunk is dropped and the stager stops
    set_consumer(engine, "loop.current_stage = hafd.live_stage()")
    wait_until_stage_dropped(engine)
    wait_until(
        lambda: STOP_LINE in haf_log(haf_node).partition(LIVE_LINE)[2],
        "the stager logging its stop after hived went live",
    )
    engine.dispose()
