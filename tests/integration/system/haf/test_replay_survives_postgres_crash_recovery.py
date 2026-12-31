# private-test-exempt: paths_to_executables from test_tools.__private locates the hived binary under test, as test_dump_load_instance_scripts.py does; test_tools exposes no public equivalent.
import glob
import os
import re
import signal
import socket
import subprocess
import threading
import time
from pathlib import Path
from typing import Callable, Iterator, NamedTuple

import pytest
import sqlalchemy
from sqlalchemy import text
from sqlalchemy.pool import NullPool
from test_tools.__private import paths_to_executables

import test_tools as tt

from haf_local_tools.haf_node import HafNode
from haf_local_tools.system.haf import (
    assert_are_blocks_sync_with_haf_db,
    connect_nodes,
    create_and_run_init_node_with_retry,
    prepare_and_send_transactions,
)

SCRIPTS_DIR = Path(__file__).resolve().parents[4] / "scripts"
LOCK_WAIT_TIMEOUT_SECONDS = 120
# Above any block count hived estimates for the replay (it counts from the block log's timestamps to now):
# the constraints stay, so the replay is flushed in a single transaction, blocks first, operations later.
KEEP_CONSTRAINTS_THRESHOLD = 2_000_000_000
# An advisory lock rather than a table lock, so that only rows written to hafd.operations wait for the
# "application" holding it, not the DDL hived runs on the irreversible tables when it starts.
ADVISORY_LOCK_KEY = 518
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
HIVED_WAITS_FOR_LOCK = (
    "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid "
    f"WHERE l.locktype = 'advisory' AND l.objid = {ADVISORY_LOCK_KEY} AND NOT l.granted AND a.usename = 'hived'"
)


def hived_waits_out_recovery() -> bool:
    """Whether the hived under test was built with the crash-recovery wait (its psql-recovery-wait option)."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "--psql-recovery-wait" in help_text


class PrivatePostgres(NamedTuple):
    url: str
    log: Path
    data_dir: Path


def postgres_bin_dir() -> Path:
    candidates = sorted(
        glob.glob("/usr/lib/postgresql/*/bin/initdb"),
        key=lambda path: int(Path(path).parts[-3]),
    )
    assert candidates, "no PostgreSQL server binaries under /usr/lib/postgresql"
    return Path(candidates[-1]).parent


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port: int = sock.getsockname()[1]
        return port


def create_haf_database(url: str) -> None:
    admin_engine = sqlalchemy.create_engine(
        url + "/postgres", poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    with admin_engine.connect() as conn:
        conn.exec_driver_sql((SCRIPTS_DIR / "haf_builtin_roles.sql").read_text())
        conn.execute(
            text(
                "CREATE ROLE haf_admin WITH LOGIN SUPERUSER INHERIT CREATEDB NOCREATEROLE NOREPLICATION IN ROLE haf_administrators_group"
            )
        )
        conn.execute(
            text(
                "CREATE DATABASE haf_block_log WITH OWNER haf_admin ENCODING UTF8 LC_COLLATE 'C' LC_CTYPE 'C' TEMPLATE template0"
            )
        )
        conn.execute(
            text(
                "GRANT CREATE ON DATABASE haf_block_log TO hive_applications_owner_group"
            )
        )
    admin_engine.dispose()

    haf_engine = sqlalchemy.create_engine(
        url.replace("postgres@", "haf_admin@") + "/haf_block_log",
        poolclass=NullPool,
        isolation_level="AUTOCOMMIT",
    )
    with haf_engine.connect() as conn:
        conn.execute(text("CREATE EXTENSION hive_fork_manager CASCADE"))
    haf_engine.dispose()


@pytest.fixture
def private_postgres(tmp_path: Path) -> Iterator[PrivatePostgres]:
    """
    A PostgreSQL cluster of the test's own: killing a backend makes the postmaster end every session of its
    cluster and run crash recovery, which must not hit the tests running in parallel on the shared one.
    Its processes belong to the test's user, so the test can kill one.
    """
    bin_dir = postgres_bin_dir()
    data_dir = tmp_path / "pgdata"
    port = free_port()
    subprocess.run(
        [
            bin_dir / "initdb",
            "--pgdata",
            data_dir,
            "--username",
            "postgres",
            "--auth",
            "trust",
            "--encoding",
            "UTF8",
        ],
        check=True,
        capture_output=True,
    )
    # No checkpoint moves the redo point past the WAL a test writes to make its crash recovery last.
    options = f"-p {port} -k {tmp_path} -c listen_addresses=127.0.0.1 -c restart_after_crash=on -c checkpoint_timeout=1h -c max_wal_size=4GB"
    log = tmp_path / "postgres.log"
    subprocess.run(
        [
            bin_dir / "pg_ctl",
            "--pgdata",
            data_dir,
            "--log",
            log,
            "--options",
            options,
            "--wait",
            "start",
        ],
        check=True,
        capture_output=True,
    )
    try:
        url = f"postgresql://postgres@127.0.0.1:{port}"
        create_haf_database(url)
        yield PrivatePostgres(url, log, data_dir)
    finally:
        subprocess.run(
            [bin_dir / "pg_ctl", "--pgdata", data_dir, "--mode", "immediate", "stop"],
            check=False,
        )


def kill_backend_when_hived_waits_for_lock(
    url: str, backend_pid: int, errors: list[Exception]
) -> None:
    try:
        engine = sqlalchemy.create_engine(
            url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
        )
        deadline = time.monotonic() + LOCK_WAIT_TIMEOUT_SECONDS
        with engine.connect() as conn:
            while conn.execute(text(HIVED_WAITS_FOR_LOCK)).scalar_one() == 0:
                assert time.monotonic() < deadline, (
                    "hived never waited for the advisory lock on its hafd.operations inserts"
                )
                time.sleep(0.2)
        engine.dispose()
        os.kill(backend_pid, signal.SIGKILL)
    except Exception as error:  # handed to the test's thread, which re-raises it
        errors.append(error)


def test_replay_survives_postgres_crash_recovery(
    private_postgres: PrivatePostgres,
) -> None:
    """
    A backend of an application is killed with SIGKILL while hived's replay flush, one transaction that
    already copied the blocks, waits for an advisory lock the application holds before it can insert into
    hafd.operations. PostgreSQL ends every session and runs crash recovery; hived runs the lost transaction
    again from its start, so the flush does not fail, hived keeps running and the database holds every
    replayed block.
    """
    if not hived_waits_out_recovery():
        pytest.skip(
            "the hived under test predates the crash-recovery wait (no --psql-recovery-wait option)"
        )
    init_node = create_and_run_init_node_with_retry()
    transaction_0, transaction_1 = prepare_and_send_transactions(init_node)
    stop_block = transaction_1["block_num"]

    # the cluster is thrown away with the test
    haf_node = HafNode(
        database_url=private_postgres.url + "/haf_block_log", keep_database=True
    )
    haf_node.config.psql_index_threshold = KEEP_CONSTRAINTS_THRESHOLD

    app_engine = sqlalchemy.create_engine(
        haf_node.database_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    app = app_engine.connect()
    app.exec_driver_sql(HOLD_OPERATIONS_INSERTS)
    app_pid = app.execute(text("SELECT pg_backend_pid()")).scalar_one()
    app.execute(text(f"SELECT pg_advisory_lock({ADVISORY_LOCK_KEY})"))

    errors: list[Exception] = []
    killer = threading.Thread(
        target=kill_backend_when_hived_waits_for_lock,
        args=(haf_node.database_url, app_pid, errors),
    )
    killer.start()
    try:
        haf_node.run(
            replay_from=init_node.block_log,
            stop_at_block=stop_block,
            wait_for_live=False,
        )
    finally:
        killer.join()
        app.invalidate()
        app_engine.dispose()
    if errors:
        raise errors[0]

    haf_node.session.close()
    haf_node.wait_for_transaction_in_database(transaction_0, timeout=60)
    haf_node.wait_for_transaction_in_database(transaction_1, timeout=60)
    assert_are_blocks_sync_with_haf_db(haf_node, stop_block)
    assert haf_node.is_running()

    log = (haf_node.directory / "stderr.log").read_text(errors="replace")
    assert "in the middle of a transaction" in log
    assert "Running again, from its start, a transaction" in log
    # a flush that fails is only logged here: the plugin notifications swallow its exception
    assert "Caught unexpected exception in plugin" not in log
    assert "HAF is stopping synchronization" not in log
    haf_node.close()

    postgres_log = private_postgres.log.read_text(errors="replace")
    assert f"(PID {app_pid}) was terminated by signal 9" in postgres_log
    assert "all server processes terminated; reinitializing" in postgres_log


# Below any crash recovery the test holds: only the recovery wait keeps the index monitor reconnecting.
INDEX_MONITOR_RETRY_BUDGET_SECONDS = 1
RECOVERY_TIMEOUT_SECONDS = 180
APP_CONTEXT = "crash_app"
APP_INDEX = "crash_app_blocks_signing_key_idx"
# Enough WAL that replaying it outlasts the polling that pauses the recovery.
FILLER_ROWS = 5_000_000
INDEX_BUILD_WAITS_FOR_SNAPSHOT = (
    "SELECT count(*) FROM pg_stat_activity "
    f"WHERE query ILIKE 'CREATE INDEX CONCURRENTLY%{APP_INDEX}%' AND wait_event_type = 'Lock'"
)
# libpq's error text, which the line quotes, ends with a newline and may carry a DETAIL line.
MONITOR_WAITS_FOR_RECOVERY = re.compile(
    r"Index monitor is waiting for PostgreSQL to finish starting up or recovering: .*?\(failing for (\d+) of",
    re.DOTALL,
)


# test-tools' NodeConfig has no member for the option, so it goes to hived on the command line, as in
# test_massive_sync_vacuum_span.py.
_NodeArgumentsWithIndexMonitorRetryBudget = type(
    "_NodeArgumentsWithIndexMonitorRetryBudget",
    (tt.NodeArguments,),
    {
        "__annotations__": {"psql_index_monitor_retry_budget": str | None},
        "psql_index_monitor_retry_budget": None,
    },
)


def index_monitor_waits_out_recovery() -> bool:
    """Whether the index monitor of the hived under test keeps reconnecting for psql-recovery-wait while PostgreSQL recovers."""
    help_text = subprocess.run(
        [paths_to_executables.get_path_of("hived"), "--help"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return "keeps reconnecting for psql-recovery-wait" in " ".join(help_text.split())


def wait_until(
    condition: Callable[[], bool],
    what: str | Callable[[], str],
    timeout: float = RECOVERY_TIMEOUT_SECONDS,
) -> None:
    deadline = time.monotonic() + timeout
    while not condition():
        if time.monotonic() >= deadline:
            raise AssertionError(
                f"{what if isinstance(what, str) else what()} within {timeout} seconds"
            )
        time.sleep(0.5)


def postmaster_pid(data_dir: Path) -> int:
    return int((data_dir / "postmaster.pid").read_text().splitlines()[0])


def pause_crash_recovery(data_dir: Path) -> int:
    """
    Stops the startup process of the cluster's crash recovery with SIGSTOP, so PostgreSQL refuses connections as
    recovering for as long as the test needs; returns its pid.
    """
    postmaster = postmaster_pid(data_dir)
    children = Path(f"/proc/{postmaster}/task/{postmaster}/children")
    deadline = time.monotonic() + RECOVERY_TIMEOUT_SECONDS
    while time.monotonic() < deadline:
        for pid in children.read_text().split():
            try:
                command = Path(f"/proc/{pid}/cmdline").read_bytes()
                if command.startswith(b"postgres: startup"):
                    os.kill(int(pid), signal.SIGSTOP)
                    return int(pid)
            except (FileNotFoundError, ProcessLookupError):
                # the child exited before the open, or between it and the read or the signal
                continue
        time.sleep(0.002)
    raise AssertionError("the crash recovery ended before the test could pause it")


def index_monitor_waited_past_its_budget(log_path: Path) -> bool:
    log = log_path.read_text(errors="replace")
    return any(
        int(failing_for) >= INDEX_MONITOR_RETRY_BUDGET_SECONDS
        for failing_for in MONITOR_WAITS_FOR_RECOVERY.findall(log)
    )


def database_failures_in_log(log_path: Path) -> str:
    """hived's last log lines about its database connections, for an assertion message."""
    lines = [
        line
        for line in log_path.read_text(errors="replace").splitlines()
        if "Index monitor" in line
        or "Transaction controller" in line
        or "Fatal error" in line
        or "FATAL" in line
    ]
    return "\n".join(lines[-20:])


def test_live_sync_index_monitor_survives_postgres_crash_recovery(
    private_postgres: PrivatePostgres,
) -> None:
    """
    In live sync, with an application's index being built by hived's index monitor, the application's backend,
    whose open snapshot the build waits for, is killed with SIGKILL. PostgreSQL ends every session, the build among
    them, and its crash recovery is held for longer than psql-index-monitor-retry-budget. The index monitor keeps
    reconnecting while PostgreSQL refuses connections as recovering, as psql-recovery-wait allows, instead of
    shutting hived down; once the recovery ends it drops the interrupted build's invalid index and builds it again,
    and hived keeps syncing blocks.
    """
    if not index_monitor_waits_out_recovery():
        pytest.skip(
            "the index monitor of the hived under test predates waiting out crash recovery (psql-recovery-wait)"
        )
    init_node = create_and_run_init_node_with_retry()

    # the cluster is thrown away with the test
    haf_node = HafNode(
        database_url=private_postgres.url + "/haf_block_log", keep_database=True
    )
    connect_nodes(init_node, haf_node)
    haf_node.run(
        wait_for_live=True,
        arguments=_NodeArgumentsWithIndexMonitorRetryBudget(
            psql_index_monitor_retry_budget=str(INDEX_MONITOR_RETRY_BUDGET_SECONDS)
        ),
    )
    haf_node.session.close()
    hived_log = haf_node.directory / "stderr.log"

    admin_url = haf_node.database_url.replace("postgres@", "haf_admin@")
    admin_engine = sqlalchemy.create_engine(
        admin_url, poolclass=NullPool, isolation_level="AUTOCOMMIT"
    )
    with admin_engine.connect() as admin:
        admin.execute(text("CREATE TABLE public.filler( n INTEGER )"))
        admin.execute(
            text(
                f"INSERT INTO public.filler SELECT generate_series( 1, {FILLER_ROWS} )"
            )
        )
        admin.execute(text(f"CREATE SCHEMA {APP_CONTEXT}"))
        admin.execute(
            text(
                f"SELECT hive.app_create_context( '{APP_CONTEXT}', '{APP_CONTEXT}', _is_forking => FALSE )"
            )
        )

    app_engine = sqlalchemy.create_engine(
        admin_url, poolclass=NullPool, isolation_level="REPEATABLE READ"
    )
    app = app_engine.connect()
    app_pid = app.execute(text("SELECT pg_backend_pid()")).scalar_one()

    def index_build_waits_for_app() -> bool:
        with admin_engine.connect() as admin:
            return bool(
                admin.execute(text(INDEX_BUILD_WAITS_FOR_SNAPSHOT)).scalar_one()
            )

    def index_status() -> tuple[str | None, bool | None]:
        try:
            with admin_engine.connect() as admin:
                row = admin.execute(
                    text(
                        "SELECT ic.status, i.indisvalid FROM hafd.indexes_constraints ic "
                        "LEFT JOIN pg_index i ON i.indexrelid = to_regclass( 'hafd.' || ic.index_constraint_name ) "
                        "WHERE ic.index_constraint_name = :index"
                    ),
                    {"index": APP_INDEX},
                ).one()
                return row.status, row.indisvalid
        except sqlalchemy.exc.OperationalError:
            return None, None

    try:
        with admin_engine.connect() as admin:
            admin.execute(
                text("SELECT hive.register_index_dependency( :ctx, :cmd )"),
                {
                    "ctx": APP_CONTEXT,
                    "cmd": f"CREATE INDEX {APP_INDEX} ON hafd.blocks ( signing_key )",
                },
            )
        wait_until(
            index_build_waits_for_app,
            "the index monitor's build never waited for the application's snapshot",
        )

        os.kill(app_pid, signal.SIGKILL)
        startup_pid = pause_crash_recovery(private_postgres.data_dir)
        try:
            wait_until(
                lambda: index_monitor_waited_past_its_budget(hived_log),
                lambda: (
                    "the index monitor never waited for the recovery past psql-index-monitor-retry-budget "
                    f"(hived running: {haf_node.is_running()}); its log:\n{database_failures_in_log(hived_log)}\n"
                ),
            )
        finally:
            os.kill(startup_pid, signal.SIGCONT)
    finally:
        app.invalidate()
        app_engine.dispose()

    wait_until(
        lambda: (
            "Index monitor reconnected to the database"
            in hived_log.read_text(errors="replace")
        ),
        lambda: (
            "the index monitor never reconnected after the recovery "
            f"(hived running: {haf_node.is_running()}); its log:\n{database_failures_in_log(hived_log)}\n"
        ),
    )
    wait_until(
        lambda: index_status() == ("created", True),
        f"{APP_INDEX} was not built again after its build was interrupted",
    )

    def synced_head() -> int:
        with admin_engine.connect() as admin:
            return int(
                admin.execute(
                    text("SELECT max( num ) FROM hive.blocks_view")
                ).scalar_one()
            )

    head_after_recovery = synced_head()
    wait_until(
        lambda: synced_head() > head_after_recovery + 2,
        "hived synced no blocks after the recovery",
    )
    admin_engine.dispose()
    assert haf_node.is_running()

    log = hived_log.read_text(errors="replace")
    assert "Dropping invalid index after failed creation" in log
    assert "Fatal error in poll_and_create_indexes thread" not in log
    assert "HAF is stopping synchronization" not in log
    haf_node.close()

    postgres_log = private_postgres.log.read_text(errors="replace")
    assert f"(PID {app_pid}) was terminated by signal 9" in postgres_log
    assert "all server processes terminated; reinitializing" in postgres_log
