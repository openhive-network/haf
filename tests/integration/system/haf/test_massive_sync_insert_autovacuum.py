# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_replay_survives_postgres_crash_recovery.py does; test_tools exposes no public equivalent.
import os
import signal
import subprocess
import threading
import time
from pathlib import Path

import pytest
import sqlalchemy
from sqlalchemy import text
from sqlalchemy.pool import NullPool
from test_tools.__private import paths_to_executables

import test_tools as tt

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    create_and_run_init_node_with_retry,
    prepare_and_send_transactions,
)

# hafd.account_operations is partitioned: its partitions, here only the default one, carry the storage options
VACUUMED_TABLES = ["account_operations_default", "blocks", "operations", "transactions"]
LOCK_WAIT_TIMEOUT_SECONDS = 120
# Above any block count hived estimates for the replay: the constraints stay, so the replay is flushed in a
# single transaction, which the kill rolls back, leaving no block for the restarted replay to collide with.
KEEP_CONSTRAINTS_THRESHOLD = 2_000_000_000
# An advisory lock rather than a table lock, so that only rows written to hafd.operations wait,
# not the DDL hived runs on the irreversible tables when it starts.
ADVISORY_LOCK_KEY = 550
HOLD_OPERATIONS_INSERTS = f"""
CREATE FUNCTION public.wait_for_advisory_lock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock_shared({ADVISORY_LOCK_KEY});
    RETURN NULL;
END
$$;
CREATE TRIGGER wait_for_advisory_lock BEFORE INSERT ON hafd.operations
    FOR EACH STATEMENT EXECUTE FUNCTION public.wait_for_advisory_lock();
"""
RELEASE_OPERATIONS_INSERTS = """
DROP TRIGGER wait_for_advisory_lock ON hafd.operations;
DROP FUNCTION public.wait_for_advisory_lock();
"""
HIVED_WAITS_FOR_LOCK = (
    "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid "
    f"WHERE l.locktype = 'advisory' AND l.objid = {ADVISORY_LOCK_KEY} AND NOT l.granted AND a.usename = 'hived'"
    " AND a.datname = current_database()"
)
INSERT_THRESHOLDS = (
    "SELECT relname::text, opt FROM pg_class, unnest(reloptions) AS opt "
    "WHERE relnamespace = 'hafd'::regnamespace AND opt LIKE 'autovacuum_vacuum_insert_threshold=%'"
)


def hived_vacuums_massive_sync() -> bool:
    """Whether the hived under test vacuums the tables of a massive sync itself (its psql-massive-sync-vacuum option)."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "--psql-massive-sync-vacuum" in help_text


def hived_pid(haf_node: HafNode) -> int:
    """The pid of the hived process running on haf_node's data directory (test_tools keeps its process private)."""
    data_dir = str(haf_node.directory)
    pids = []
    for proc in Path("/proc").iterdir():
        if not proc.name.isdigit():
            continue
        try:
            cmdline = (proc / "cmdline").read_bytes().split(b"\0")
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
        if Path(cmdline[0].decode()).name == "hived" and data_dir.encode() in cmdline:
            pids.append(int(proc.name))
    assert len(pids) == 1, f"expected one hived on {data_dir}, found pids {pids}"
    return pids[0]


def kill_hived_when_it_waits_for_lock(
    haf_node: HafNode, thresholds: dict[str, str], errors: list[Exception]
) -> None:
    """Records the insert thresholds while hived's replay flush waits for the lock, then kills hived."""
    try:
        engine = sqlalchemy.create_engine(
            haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
        )
        deadline = time.monotonic() + LOCK_WAIT_TIMEOUT_SECONDS
        with engine.connect() as conn:
            while conn.execute(text(HIVED_WAITS_FOR_LOCK)).scalar_one() == 0:
                assert time.monotonic() < deadline, (
                    "hived never waited for the advisory lock on its hafd.operations inserts"
                )
                time.sleep(0.2)
            thresholds.update(dict(conn.execute(text(INSERT_THRESHOLDS)).all()))
        engine.dispose()
        os.kill(hived_pid(haf_node), signal.SIGKILL)
    except Exception as error:  # handed to the test's thread, which re-raises it
        errors.append(error)


def wait_until_hived_disconnected(engine: sqlalchemy.Engine) -> None:
    """hived's backends notice the kill only once their COPY reads from the closed connection."""
    deadline = time.monotonic() + LOCK_WAIT_TIMEOUT_SECONDS
    with engine.connect() as conn:
        while (
            conn.execute(
                text(
                    "SELECT count(*) FROM pg_stat_activity"
                    " WHERE usename = 'hived' AND datname = current_database()"
                )
            ).scalar_one()
            > 0
        ):
            assert time.monotonic() < deadline, "hived's sessions outlived its kill"
            time.sleep(0.2)


def test_insert_autovacuum_restored_after_restart_mid_replay(haf_node: HafNode) -> None:
    """
    hived is killed in the middle of a replay, while its flush waits to insert into hafd.operations: insert
    autovacuum of the tables hived vacuums itself is off then, and nothing turns it back on before hived dies.
    The replay restarted on the same database ends with it back on, and the tables' insert scale factor intact.
    """
    if not hived_vacuums_massive_sync():
        pytest.skip(
            "the hived under test predates its own massive sync vacuum (no --psql-massive-sync-vacuum option)"
        )
    # GIVEN
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    stop_block = transaction_1["block_num"]
    haf_node.config.psql_index_threshold = KEEP_CONSTRAINTS_THRESHOLD

    admin_engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    app = admin_engine.connect()
    app.exec_driver_sql(HOLD_OPERATIONS_INSERTS)
    app.execute(text(f"SELECT pg_advisory_lock({ADVISORY_LOCK_KEY})"))

    thresholds_during_replay: dict[str, str] = {}
    errors: list[Exception] = []
    killer = threading.Thread(
        target=kill_hived_when_it_waits_for_lock,
        args=(haf_node, thresholds_during_replay, errors),
    )
    killer.start()
    try:
        # exit_at_block makes the run blocking: it ends when hived dies
        with pytest.raises(tt.exceptions.FailedToStartExecutableError):
            haf_node.run(replay_from=init_node.block_log, exit_at_block=stop_block)
    finally:
        killer.join()
        app.close()
    if errors:
        raise errors[0]

    assert thresholds_during_replay == {
        table: "autovacuum_vacuum_insert_threshold=-1" for table in VACUUMED_TABLES
    }, "insert autovacuum should be off during the massive sync"

    wait_until_hived_disconnected(admin_engine)
    with admin_engine.connect() as conn:
        assert (
            dict(conn.execute(text(INSERT_THRESHOLDS)).all())
            == thresholds_during_replay
        ), "the killed replay should have left insert autovacuum off"
        conn.exec_driver_sql(RELEASE_OPERATIONS_INSERTS)
        # what psql-force-open-inconsistent would let hived repair: the killed flush committed no block
        assert conn.execute(text("SELECT count(*) FROM hafd.blocks")).scalar_one() == 0
        conn.execute(text("UPDATE hafd.hive_state SET is_dirty = FALSE"))

    # WHEN
    haf_node.run(
        replay_from=init_node.block_log,
        stop_at_block=stop_block,
        wait_for_live=False,
    )
    haf_node.wait_for_transaction_in_database(transaction_0)
    haf_node.wait_for_transaction_in_database(transaction_1)

    # THEN
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    with admin_engine.connect() as conn:
        assert dict(conn.execute(text(INSERT_THRESHOLDS)).all()) == {}, (
            "insert autovacuum should be back on after the restarted massive sync"
        )
        scale_factors = dict(
            conn.execute(
                text(
                    "SELECT relname::text, opt FROM pg_class, unnest(reloptions) AS opt "
                    "WHERE relnamespace = 'hafd'::regnamespace AND opt LIKE 'autovacuum_vacuum_insert_scale_factor=%'"
                )
            ).all()
        )
    admin_engine.dispose()
    assert scale_factors == {
        table: "autovacuum_vacuum_insert_scale_factor=0.005"
        for table in VACUUMED_TABLES
    }

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "PROFILE: Massive sync vacuum up to block" in log


START_STATE_LOG_LINE = "Entered START sync state"
# hived's lock timeout (3 s) for each table, with room for its start
START_TIMEOUT_SECONDS = 60
# hived's retry interval (30 s), twice, with room for the replay's end
RESTORE_TIMEOUT_SECONDS = 120


def release_lock_when_hived_starts(
    haf_node: HafNode,
    lock_holder: sqlalchemy.Connection,
    started_while_locked: list[bool],
) -> None:
    """Holds the lock until hived enters its START state or START_TIMEOUT_SECONDS pass, then releases it."""
    log = haf_node.directory / "stderr.log"
    deadline = time.monotonic() + START_TIMEOUT_SECONDS
    try:
        while time.monotonic() < deadline:
            if log.exists() and START_STATE_LOG_LINE in log.read_text(errors="replace"):
                started_while_locked.append(True)
                return
            time.sleep(0.2)
        started_while_locked.append(False)
    finally:
        lock_holder.rollback()


def test_start_does_not_wait_for_a_lock_on_a_table_to_restore(
    haf_node: HafNode,
) -> None:
    """
    hived starts while hafd.operations still has insert autovacuum off and another session holds a lock its
    ALTER TABLE waits for (as a long VACUUM or CREATE INDEX would): hived reaches its START state without waiting
    for that session, warns which session holds the table, and turns insert autovacuum back on once it is released.
    """
    if not hived_vacuums_massive_sync():
        pytest.skip(
            "the hived under test predates its own massive sync vacuum (no --psql-massive-sync-vacuum option)"
        )
    # GIVEN
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    stop_block = transaction_1["block_num"]

    admin_engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    with admin_engine.connect() as conn:
        conn.execute(
            text(
                "ALTER TABLE hafd.operations SET ( autovacuum_vacuum_insert_threshold = -1 )"
            )
        )
    lock_engine = sqlalchemy.create_engine(haf_node.database_url, poolclass=NullPool)
    lock_holder = lock_engine.connect()
    lock_holder.execute(
        text("LOCK TABLE hafd.operations IN SHARE UPDATE EXCLUSIVE MODE")
    )
    holder_pid = lock_holder.execute(text("SELECT pg_backend_pid()")).scalar_one()

    started_while_locked: list[bool] = []
    releaser = threading.Thread(
        target=release_lock_when_hived_starts,
        args=(haf_node, lock_holder, started_while_locked),
    )
    releaser.start()

    # WHEN
    try:
        haf_node.run(
            replay_from=init_node.block_log,
            stop_at_block=stop_block,
            wait_for_live=False,
        )
        haf_node.wait_for_transaction_in_database(transaction_0)
        haf_node.wait_for_transaction_in_database(transaction_1)
    finally:
        releaser.join()
        lock_holder.close()
        lock_engine.dispose()

    # THEN
    assert started_while_locked == [True], (
        f"hived should enter its START state while another session locks hafd.operations, within {START_TIMEOUT_SECONDS} s"
    )
    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "Insert autovacuum of hafd.operations is still off" in log
    assert f"pid {holder_pid} (client backend, ShareUpdateExclusiveLock)" in log, (
        "the warning should name the session holding the lock"
    )

    deadline = time.monotonic() + RESTORE_TIMEOUT_SECONDS
    with admin_engine.connect() as conn:
        while (thresholds := dict(conn.execute(text(INSERT_THRESHOLDS)).all())) != {}:
            assert time.monotonic() < deadline, (
                f"insert autovacuum should be back on once the lock is released, still off: {thresholds}"
            )
            time.sleep(1)
    admin_engine.dispose()
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
