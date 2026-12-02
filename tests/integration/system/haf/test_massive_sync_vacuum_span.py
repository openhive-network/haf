# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_massive_sync_insert_autovacuum.py does; test_tools exposes no public equivalent.
import re
import subprocess

import pytest
from test_tools.__private import paths_to_executables

import test_tools as tt

from haf_local_tools import get_irreversible_block
from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    create_and_run_init_node_with_retry,
)

GENERATED_BLOCKS = 20_000
GENERATE_CHUNK = 1_000
# Several MB of the four tables, so a 1 MB span leaves room for more than one pass before the last one.
MIN_REPLAYED_BLOCKS = 15_000
SPAN_MB = 1
REPLAY_TIMEOUT_SECONDS = 300
SPAN_LINE = re.compile(
    r"Massive sync vacuum passes run every (\d+) pages \((\d+) MB\) the tables grow, (.+?)\s*$",
    re.MULTILINE,
)
PASS_LINE = re.compile(
    r"PROFILE: Massive sync vacuum up to block (\d+): span (\d+) pages"
)


# test-tools' NodeConfig has no member for the option, so it goes to hived on the command line. The class is built
# with type() because a class statement subclassing test-tools' untyped NodeArguments fails strict type checking.
_NodeArgumentsWithVacuumSpan = type(
    "_NodeArgumentsWithVacuumSpan",
    (tt.NodeArguments,),
    {
        "__annotations__": {"psql_massive_sync_vacuum_span_mb": str | None},
        "psql_massive_sync_vacuum_span_mb": None,
    },
)


def hived_sets_vacuum_span() -> bool:
    """Whether the hived under test takes the span of its massive sync vacuum passes from psql-massive-sync-vacuum-span-mb."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "--psql-massive-sync-vacuum-span-mb" in help_text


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


def test_massive_sync_vacuum_passes_follow_the_set_span(haf_node: HafNode) -> None:
    """
    With psql-massive-sync-vacuum-span-mb set to 1, a replay of several MB of blocks vacuums the tables in passes
    of about 1 MB each, more than one before the last pass at the end of the sync, and hived logs that the span
    came from the option.
    """
    if not hived_sets_vacuum_span():
        pytest.skip(
            "the hived under test predates the massive sync vacuum span option (no --psql-massive-sync-vacuum-span-mb)"
        )
    # GIVEN
    init_node, stop_block = create_block_log()

    # WHEN
    # The generated blocks are 3 s apart, so the replay runs on a clock that starts at the block log's head, as in
    # test_massive_sync_pacing.py.
    haf_node.run(
        replay_from=init_node.block_log,
        stop_at_block=stop_block,
        wait_for_live=False,
        arguments=_NodeArgumentsWithVacuumSpan(
            psql_massive_sync_vacuum_span_mb=str(SPAN_MB)
        ),
        time_control=tt.StartTimeControl(start_time="head_block_time"),
        timeout=REPLAY_TIMEOUT_SECONDS,
    )

    # THEN
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    span_lines = SPAN_LINE.findall(log)
    assert len(span_lines) == 1, f"expected one span line, found {span_lines}"
    span_pages, span_mb, source = span_lines[0]
    assert int(span_mb) == SPAN_MB
    assert "psql-massive-sync-vacuum-span-mb" in source

    spans = [int(span) for _, span in PASS_LINE.findall(log)]
    # the last pass, at the end of the sync, runs whatever the span
    regular_spans = spans[:-1]
    assert len(regular_spans) > 1, (
        f"expected more than one pass before the last one with a {SPAN_MB} MB span, passes: {spans}"
    )
    assert all(span >= int(span_pages) for span in regular_spans), (
        f"a pass ran before the tables grew by {span_pages} pages: {spans}"
    )
