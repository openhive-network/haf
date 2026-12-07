# HAF under AIDEV

AIDEV verifies changes to this repository through the slots in `project.yaml`,
integrates them into `aidev/integration`, and people merge that into `develop`
through merge requests (as in hive/HAfAH and hive/haf_api_node). GitLab CI doesn't run
for AIDEV branches (`ai/*`, `session/*`, pushes to `aidev/integration`); see
`.gitlab-ci.yml` `workflow:`. `develop` requires a successful pipeline, so start one on
`aidev/integration` (web or API) before merging its MR.

## Suites

`.aidev/run-checks.sh <suite> <step>...` runs the named steps and writes
`test-results/<suite>/junit.xml`, one test case per step, plus
`test-results/<suite>/hfm-functional.xml`, one case per functional test
(`hfm-functional::<folder>/<test>`). A step whose failing tests
`hfm-functional.xml` records is reported skipped in `junit.xml`, pointing there, so
each failure is reported once, under the test's own id; a step that fails with no
failing test recorded (a crash, a broken setup) fails as itself.

`.aidev/run-checks.sh <suite> <step>... --rerun <id>...` re-runs only the named
functional tests, through the listed step that owns them, and reports to
`test-results/<suite>/rerun/<n>/`, leaving the original run's reports in place.
That is under the slot's declared `artifacts:` path, so aidev's causality check
reads a re-run on the base tree: an id its report does not name is absent on
base, a new test, not a pre-existing failure. aidev reads only reports written
after the run it grades started, and reads and keeps a run's reports before
re-running its failures, so a re-run never adds to the run it re-runs; the suite's
next run (`rm -rf test-results/<suite>`) removes it.
An argument is a reported id, a test's `.sql` path, or a Perl regex over the
names (`HFM_TEST_FILTER`); a literal id that names no test fails the re-run.
The gate slots declare this as their `rerun:` (aidev's isolation re-run and
same-SHA flake detection) and `honor_quarantine: true`: a failing test listed in
`known_failures.txt` (`aidev test quarantine <id> --reason "see #N"`) is pardoned.

| Step | What |
|---|---|
| `hfm-smoke` | the functional tests under `hive_fork_manager/context_rewind/` and `hive_fork_manager/app_api/` (200) |
| `hfm-functional` | every `hive_fork_manager` and `query_supervisor` functional test ctest registers (441) and `hive_fork_manager/test_update_script`; `RUN_SERIAL` tests run alone after the rest, `test_update_script` last |
| `cxx-scope` | a skipped case naming the candidate's changed C++/CMake/`hive` files other than libhfm's (`src/hive_fork_manager/shared_lib/`) and libquery_supervisor's (`src/query_supervisor/`), which these checks do not verify (the `haf_system` suite runs every system test on a hived built from them: *The candidate's hived*) |

How the functional tests run (`.aidev/hfm-functional.sh`): inside the HAF image, as the
maintenance script of `/home/hived/docker_entrypoint.sh` (which starts PostgreSQL), the
way CI's `hfm_functional_tests` runs `scripts/maintenance-scripts/run_hfm_functional_tests.sh`.
Before starting the entrypoint, `run-checks.sh` installs the candidate's extension SQL
(`.aidev/install-candidate-hfm.sh`) as `Dockerfile.sql-overlay` does
(`scripts/generate_extension_sql.sh`, then `libhfm-<version>.so` pointed at the image's own
`libhfm`), as the default version `aidev<timestamp>`. The entrypoint then creates
`hive_fork_manager` in `haf_block_log` from that SQL, not from the image's own, which in an
image AIDEV built (*The test runtime image*) is the base's and older than its libhfm: a
candidate that drops a C function (as the operation list changes when `hive` is bumped) would
otherwise fail the entrypoint's `CREATE EXTENSION` before any test. If the candidate's SQL
declares a C function the image's `libhfm` does not export (`.aidev/missing_c_symbols.py`),
the entrypoint is not started: a single failing case `hfm/libhfm-symbols` names the symbols,
the SQL's version and the library file with its version, and no test runs; the image's libhfm
was not built from these sources. `hfm-functional.sh` then checks that `haf_block_log`'s
extension is the installed candidate version, and otherwise records a single failing case
`hfm/extension-version` naming both and runs no test.
Otherwise it reads the test list from the `ADD_SQL_FUNCTIONAL_TEST` lines and `RUN_SERIAL`
properties of `tests/integration/functional/{hive_fork_manager,query_supervisor}/CMakeLists.txt`,
and runs each through `tools/test.sh` (8 at a time; `HFM_TEST_JOBS`), so no CMake configure
and no `hive` submodule checkout is needed. With them it runs the `ADD_EXAMPLES_FUNCTIONAL_TESTS`
of `hive_fork_manager` (the Python example applications, `hfm-functional::hive_fork_manager/examples/<name>`)
through `hive_fork_manager/test_examples.sh`, which pip-installs their dependencies (pexpect,
psycopg, sqlalchemy, jinja2; the HAF image has none of them; listed in
`hive_fork_manager/examples/requirements.txt`) into a venv.

The examples' dependencies: AIDEV runs the container without a network, so the `full` slot's
`hfm_functional` suite declares `.aidev/fetch-example-wheels.sh` as its host-side `prepare`
step. On the host, it runs the suite image's own Python (`AIDEV_SUITE_RUNTIME_IMAGE`, else
`environment.image`) with the host's network to download the dependencies as wheels into
`test-results/example-wheels/`, and does nothing once they are there for the same requirements
and image. This works whichever of the three runtime images the suite then runs in (CI's
`hive/haf:<commit8>`, an aidev-built `haf-source` image, or the pinned image), because all of
them have the same Ubuntu and Python. `hfm-functional.sh` checks that the wheels resolve
offline with the image's own pip and logs `== the examples install their dependencies from …`.
It then passes them to `test_examples.sh` as `HAF_EXAMPLES_WHEELS`, which installs with
`--no-index --find-links`. Without that variable, as in GitLab CI, `test_examples.sh` installs
from the index as before. When the wheels are missing (in `canary` and `baseline`, which
have no `prepare` step, unless an earlier `full` run left them in the workspace), or the host
could not fetch them (the reason is in `test-results/example-wheels.failed`; the step still
exits 0), or they do not fit the image's Python, and the index is unreachable, each example is
recorded skipped with that reason. The entrypoint needs the image's
sudo-capable `hived` user, uid 1000 — the uid AIDEV's pull hosts and workers run as;
`run-checks.sh` fails with that reason under any other uid.

When `hive_fork_manager/CMakeLists.txt` registers `test_update_script` (CI's ctest runs it
after the functional tests), `hfm-functional` runs `test_update_script.sh` too, alone after
every other test, as `hfm-functional::hive_fork_manager/test_update_script`: it updates the
extension the step installed (about 2 minutes), with the update-script generator
`generate_extension_sql.sh` writes from the candidate's
`hive_fork_manager_update_script_generator.sh.in`. So every `full`, `canary` and `baseline`
run covers the update path, whatever the candidate changed; `quick` does not. To run it alone
(`full` has two suites, so pass-through arguments name one with `--suite`):

```bash
aidev test run --slot full --suite hfm_functional -- --rerun hfm-functional::hive_fork_manager/test_update_script
```

| Slot | Suites: steps |
|---|---|
| quick, coverage | hfm-smoke (+ cxx-scope on quick) |
| full | `hfm_functional`: hfm-functional, cxx-scope; `haf_system`: the HAF system tests the change selects (*The haf-system suite*) |
| canary | hfm-functional, cxx-scope |
| baseline | hfm-functional |

Not covered yet: hived's mainnet build (the source image builds libhfm and libquery_supervisor for the mainnet, and libhfm, hived and its tools for the testnet the system tests run), the C++ unit tests, `test.functional.update.*` (each functional
test re-run on a database updated by the generator; CI runs them on develop and master only), replay, forking and application tests, the system
tests no change selects (and all of them on `canary` and `baseline`), and shellcheck (`scripts/` has 8 error-severity findings today). They stay in
GitLab CI.

To run by hand:

```bash
docker run --rm --network none --user 1000:1000 -v "$PWD:/work" -w /work \
    "$(grep -o 'registry[^"]*aidev-tests@sha256:[0-9a-f]*' .aidev/project.yaml)" \
    .aidev/run-checks.sh full hfm-functional
```

## The haf-system suite (`verification.full`, `haf_system`)

The HAF system tests (`tests/integration/system/haf/`) drive a testnet hived
(`BUILD_HIVE_TESTNET`) that feeds a HAF database; CI runs them as `haf_system_tests`
in the `haf_image_build_testnet` image. The `full` slot's `haf_system` suite runs
the ones the candidate's change selects, in an image of its own (the suite's
`image:`; aidev `docs/architecture/verification-slots.md`, *A suite may run in its
own image*), which AIDEV pulls through the region cache before the slot is timed:
an image it cannot obtain refuses the slot as a retriable infrastructure failure,
not a red.

**Change-scoped.** `.aidev/haf-system-select.sh` is the suite's `select`, and
`.aidev/run-haf-system.sh` runs it again for the list. It reads the change from
`AIDEV_CHANGED_FILES_FILE` (else `git diff` from `AIDEV_BASE_REF`):

| The change touches | Tests run |
|---|---|
| `tests/integration/system/haf/test_<x>.py` (still present) | that module |
| `scripts/dump_instance.sh`, `scripts/load_instance.sh`, `scripts/dump_load_common.sh` | `test_dump_load_instance_scripts.py` |
| what hived and its tools are compiled from (`hived_inputs` in `.aidev/haf-system-change.sh`): C++ and CMake under `src/` (`sql_serializer`, `filter_utils`, `shared_lib`, …), the top-level `CMakeLists.txt`, `cmake/`, `common_includes/`, the `hive` submodule pointer | every module (`test_*.py`), on the testnet hived built from the candidate (*The candidate's hived*), as CI's `haf_system_tests` runs them all: any of them may see what a change to hived does to the database (#585's pacing change broke only `test_operation_stage.py`) |
| any other path under `tests/integration/system/haf/` or `tests/integration/haf-local-tools/`, `tests/integration/conftest.py` (the fixtures every system test uses), `tests/integration/pytest.ini` (the suite's per-test timeout and `mirrornet` marker), `src/hive_fork_manager/hived_api.sql`, the rest of `src/sql_serializer/` and `src/hive_fork_manager/shared_lib/`, or the suite's own files (`.aidev/haf-system-select.sh`, `haf-system-change.sh`, `haf-system.sh`, `run-haf-system.sh`, `haf-system-tests.txt`, `system_test_cases.py`, `install-candidate-hfm.sh`, `runtime/Dockerfile.system`, and the libhfm and hived hand-over: `prepare-haf-system.sh`, `fetch-candidate-libhfm.sh`, `fetch-candidate-hived.sh`, `source-images.sh`, `run-checks.sh`, `runtime/Dockerfile.source`) | the core modules in `.aidev/haf-system-tests.txt` (about 5 minutes, 4 at a time; `HAF_SYSTEM_JOBS`) |
| none of these | none: the select exits 77 and the suite is reported skipped, its reason `the change touches none of …` |
| unknown (no changed-files list or base ref, e.g. a by-hand run) | the core modules |

A changed module is run whole, under the image's testnet hived, as CI's job runs it
(`-m "not mirrornet"`, its binaries, `SETUP_SCRIPTS_PATH`, `HELPY_*` settings and 60 s
`TEST_TOOLS_NODE_DEFAULT_WAIT_FOR_LIVE_TIMEOUT`, `PG_ACCESS` trusting 127.0.0.1).

**The candidate's SQL.** `.aidev/haf-system.sh`, the entrypoint's maintenance script,
installs the candidate's hive_fork_manager SQL with `.aidev/install-candidate-hfm.sh`
(the same install `hfm-functional` does) and then recreates `haf_block_log` with
the candidate's `scripts/setup_db.sh`. Every `HafNode` database is a copy of
`haf_block_log` (`create_database(…, template="haf_block_log")`), so the hived of
every test connects to the candidate's `hive.connect()` and the rest of its SQL.

**The candidate's libhfm.** The suite's image is pinned, so its libhfm is not built
from the candidate, and re-pinning it is no way to get the candidate's: its libhfm is
the testnet base image's (`runtime/Dockerfile.system`'s `FROM`), and no published
image holds a candidate's library before its commit lands, so a re-pin per new C
symbol would trail every change that adds one. Instead the image AIDEV builds from the candidate's tree
(*The test runtime image*) carries a libhfm built for the testnet
(`/home/hived/aidev/testnet-libhfm/`, with the hash of the
`src/hive_fork_manager/shared_lib` sources it was built from), and it reaches the
suite through the workspace, `test-results/testnet-libhfm/`. The suite's own
container has no network and no docker, and its image no compiler, so it cannot
fetch or build the library itself. Two things put it there:

- `run-checks.sh` copies it whenever it runs in that image, so in the `full` slot
  the `hfm_functional` suite, which runs first, hands it over;
- `.aidev/fetch-candidate-libhfm.sh`, part of the suite's `prepare` step
  (`.aidev/prepare-haf-system.sh`), which aidev runs
  on the host before the suite both in the `full` slot and in a run of the suite on
  its own (`--suite haf_system`). When `hfm_functional` already left the library,
  it does nothing. Otherwise it covers both runtime-image cases:
  - **aidev built the image**: it copies the library out of a local
    `aidev-runtime/haf-source:<commit>-<recipe>` image of HEAD's closest ancestor
    whose hash is the tree's, without pulling.
  - **CI built it** (aidev runs `hive/haf:<commit[:8]>` and builds no source image,
    so no host need hold one): it takes the `libhfm-*.so` of the testnet image CI
    builds alongside it, `hive/haf/testnet:<commit[:8]>`, pulling it when the host
    lacks it. CI's image carries no source hash, so the commits tried are
    HEAD's commits that changed CI's source paths and whose
    `src/hive_fork_manager/shared_lib` git tree is HEAD's, newest first; the image's
    `org.opencontainers.image.revision` commit, when the checkout has it, must have
    that tree too; and the working tree's `shared_lib` must be HEAD's. The pull is
    bounded (`HFM_FETCH_PULL_TIMEOUT`, 600 s). It is small in practice, since the
    testnet image shares most layers with the `hive/haf` image aidev already
    pulled to run the slot: for `testnet:94b77653` (482 MB compressed), 1 s on
    steem-18 and 71 s on steem-11, which held an older testnet image's layers.

  `test-results/testnet-libhfm/origin` names the image the library came from. When
  neither gives a library from the tree's `shared_lib`, the step fails naming what
  it tried and why each was refused, and the suite does not run: a
  `prepare_failure` no-verdict, not a red `libhfm-symbols`.

`haf-system.sh` installs the candidate's SQL with it (`HFM_CANDIDATE_LIBHFM_DIR`)
only when its source hash is the tree's. Otherwise (no copy, as when the step was not
run; or a copy left from other sources) the image's own libhfm is used, and a C function
the candidate's SQL needs that it lacks is `haf-system/libhfm-symbols`, whose
message says why the candidate's library was not used and how to get it.
`libhfm-symbols` is never quarantined.

Why it is done this way: the suite's image is a protected pin whose libhfm is a
published testnet image's, so no re-pin in a change's own gate can carry that change's
library (its `image_inputs` pair a re-pin with a lock or Dockerfile change, not with
C sources), and a C function the candidate adds would otherwise fail the suite until a
person re-pinned it after the change landed. The
candidate's testnet libhfm is therefore built by `.aidev/runtime/Dockerfile.source`
and handed over through `test-results/testnet-libhfm/`, guarded by the hash of the
`shared_lib` sources so a library from other sources is never installed. The suite
declares the copy as its host-side `prepare` step, so a run of `haf_system` on its
own gets the library with no manual step. When CI built the runtime image, no host
holds an aidev source image of the commit, so the step takes CI's testnet build of
the same `shared_lib` tree instead (compared as git trees, since CI's image has no
source hash), and the gate does not depend on which host it lands on. A tree with no
such library says so before the suite starts instead of failing it on symbols. `libhfm-symbols` is
never quarantined: pardoning it would hide that the candidate's SQL was tested
against a library that lacks its functions.

**The candidate's hived.** The system tests drive a testnet hived, whose
`sql_serializer` is HAF's C++, so a change to it is only tested on a hived built from
the candidate. A change touching hived's compiled inputs (`hived_inputs` in
`.aidev/haf-system-change.sh`: C++ and CMake under `src/`, the top-level
`CMakeLists.txt`, `cmake/`, `common_includes/`, the `hive` submodule) runs every system
test on the testnet `hived`, `cli_wallet`, `get_dev_key`, `compress_block_log`,
`block_log_util` and `op_body_filter` built from the candidate. Any other change runs
the tests it selects on them too when they are here and the tree's hived inputs
differ from those of `pinned_hived_commit` (`.aidev/haf-system-change.sh`), the
commit the suite image's pinned hived was built from: once the base moves past the
pin, the tree's SQL may expect what only its own hived does (#620: on the SQL after #595's partitioned
`hafd.account_operations`, which b89b0e74's hived predates, `test_contexts_compaction`'s
application processed no block on the pinned hived, and passed on the candidate's).
Without such a build it runs the pinned ones, and the `haf-system/hived-pinned` case
says that they are older than the tree's.

They are built once per source commit, by the image AIDEV already builds from the
tree (`runtime/Dockerfile.source`, *The test runtime image*), in the testnet build tree
its testnet libhfm comes from, and kept in `/home/hived/aidev/testnet-hived/bin/` with
`sources.sha256`, the hash of the sources they were built from (every file of
`CMakeLists.txt`, `cmake/`, `common_includes/`, `src/` and `hive/` but `*.sql` and
`*.md`, which aidev's `source_image.exclude` leaves out, so a tree reusing a source
commit's image has its hash). They reach the suite as the libhfm does, in
`test-results/testnet-hived/`: `run-checks.sh` copies them in the `full` slot's
`hfm_functional` suite, unless the pinned hived is the tree's own; otherwise
`.aidev/fetch-candidate-hived.sh`, the other half of the suite's `prepare` step,
copies them on the host out of the closest local `aidev-runtime/haf-source` image of
HEAD or an ancestor whose hash is the tree's, without pulling. When there is none —
the full slot's runtime is CI's `hive/haf:<commit[:8]>` image whenever CI built one,
and that image has no testnet hived — it takes them from `/home/hived/bin/` of CI's
`hive/haf/testnet:<commit[:8]>` image, as `fetch-candidate-libhfm.sh` takes the
library, pulling it when needed: only for a commit of HEAD whose hived compiled inputs
are HEAD's and the working tree's, and only when the commit the image was built from
(its `org.opencontainers.image.revision` label, read from the pulled image's id, since
CI's tags are mutable) is in the checkout and has those inputs too; they are then
recorded under the tree's sources hash, and `origin` names the image id and that
commit. A change to hived's
inputs with no such build fails that step, naming what it tried, so the suite does not
run (a `prepare_failure` no-verdict) rather than test the change on a hived that is
not its own. `run-haf-system.sh` checks the hash again inside the suite: a missing or
foreign build there is the failing case `haf-system/hived-candidate`, and no test runs.
When that cannot be told (no changed-files list or base ref, or no history of
`pinned_hived_commit`), the suite likewise runs the candidate's build when it is there
and matches, else the pinned hived. Git in the suite's container has no history of
`pinned_hived_commit`, so the prepare step records its own verdict on the pin in
`test-results/pinned-hived-verdict` (the pin, the tree's sources hash, stale or not),
which the suite uses for that pin and those sources.

Which hived ran is in every report: a passing `haf-system/hived-candidate` (the image
and commit it came from, and its sources hash) or `haf-system/hived-pinned` (the suite
image and the pinned hived's `--version`), its message the case's `system-out`, also
written to `test-results/haf-system/hived` and printed as `== hived: …`.

Why it is done this way: aidev has no per-suite "image built from the candidate" — a
suite's `image:` is a digest pin a candidate cannot move in its own gate — but it
already builds `Dockerfile.source` once per source commit (under its 3600 s build
bound, reused by every suite and attempt of that commit), and the suite already takes
the candidate's testnet libhfm from it. Building hived there keeps one build per
candidate; a test-only or docs-only candidate leaves the pinned hived for its own
when the pinned one is older than the tree and a build is here, as a hived older than
the tree's SQL fails tests the candidate did not break (#620), and is not held back
when there is none. The cost is that every source-commit build also compiles the
testnet hived, which a compiler-cache mount (sccache or ccache, whichever the toolchain
has) keeps to the changed files on a host that built an earlier commit.

**Reports.** `test-results/haf-system/junit.xml`: one case per test, its id
`haf-system::<module>.py::<test>[<param>]` (pytest's node id under the suite's name),
so `known_failures.txt` can pardon one (`honor_quarantine`) and the flake layers
re-run one by node id (`rerun:`, `run-haf-system.sh --rerun <id>...`, reporting to
`test-results/haf-system/rerun/<n>/`). A failed setup is one failing case of its own:
`haf-system/environment` (the image's venv was built from another `poetry.lock`),
`haf-system/libhfm-symbols` (the candidate's SQL declares a C function the image's
libhfm lacks), `haf-system/hived-candidate` (no testnet hived built from the candidate's
hived inputs reached the suite), `haf-system/install` or `haf-system/setup_db`; a run that failed with no
failing test recorded is `haf-system/run`. test_tools' node directories
(`generated_during_<module>/`) are moved into `test-results/haf-system/generated/`,
kept with a failing run's artifacts. To run one test (the suite's `prepare` step
hands it the candidate's libhfm when `hfm_functional` has not run in the workspace):

```bash
aidev test run --slot full --suite haf_system -- --rerun haf-system::test_replay_restart_over_populated_db.py::test_force_replay_over_populated_database_is_refused
```

**The image** (`runtime/Dockerfile.system`, `registry.gitlab.syncad.com/hive/haf/aidev-system-tests`):
`hive/haf/testnet:7683c547`, the testnet image of #567's 7683c547 (aidev/integration
b89b0e74; the mainnet base is the same commit's) — its hived is hive 1.28.10, whose
network_node_api `get_info` connection counts the locked hiveio-api requires, and keeps
af18c3a1's #433 clean-exit fix, #468 lite-mode fix, #482 hafd.contexts compactor and #550
`--psql-massive-sync-vacuum` with #552's lock-bounded ALTERs — pinned by digest, plus a venv holding
`tests/integration/haf-local-tools`' locked dependencies (`poetry install --no-root`).
AIDEV runs a suite container with no network, so nothing is installed at run time,
unlike CI's `run_haf_system_tests.sh`; `haf_local_tools` itself is imported from the
candidate's tree. Its hived and tools run while hived's compiled inputs are those of
`pinned_hived_commit`, or no build of the candidate's is here; otherwise the
candidate's run (*The candidate's hived*); libhfm is the
candidate's when it reaches the suite (*The candidate's libhfm*). Re-pin the image when
its hived should follow develop (test-only changes keep running it), and rebuild it
**in the same commit** as any change to haf-local-tools' `pyproject.toml` or
`poetry.lock` (until then the suite fails as `haf-system/environment`). The suite
declares those two files and `runtime/Dockerfile.system`, the inputs `build.sh --system`
hashes, as its `image_inputs`, so a commit that moves one of them and re-pins `image:`
runs its gate in its own image (a paired bump, no approval needed). A re-pin that moves
none of them is refused unless a maintainer approves the run, and a lock bump without
the re-pin still fails as `haf-system/environment`:

```bash
.aidev/runtime/build.sh --system --push   # registry digest if aidev-<input hash> exists, else build + push
# put the printed repo@sha256:<digest> into project.yaml's haf_system `image:`, and the
# haf_revision of its `hived --version` into pinned_hived_commit in haf-system-change.sh
```

To run it by hand (all the core tests; mount a changed-files list at
`/aidev-artifacts/changed-files.txt` and set `AIDEV_CHANGED_FILES_FILE` to scope it):

```bash
docker run --rm --network none --user 1000:1000 -v "$PWD:/work" -w /work \
    "$(grep -o 'registry[^"]*aidev-system-tests@sha256:[0-9a-f]*' .aidev/project.yaml)" \
    .aidev/run-haf-system.sh
```

## The test runtime image (`runtime/`)

AIDEV picks the image each slot runs in from the tree's native sources
(`environment.source_image`; aidev `docs/operations/project-source-image.md`). It
finds the newest commit that changed `source_image.paths` (outside `exclude`), then:

1. **CI built it**: the registry holds `hive/haf:<commit[:8]>`. That image runs,
   entrypoint cleared, and nothing is built.
2. **CI did not**: the usual case, since CI runs no pipeline for `ai/*`,
   `session/*` or `aidev/integration` pushes. AIDEV builds
   `runtime/Dockerfile.source` from the candidate's checkout, handing it the pinned
   `environment.image` as `BASE_IMAGE`, pushes it to its runtime registry as
   `aidev-runtime/haf-source:<commit[:8]>-<recipe digest>`, and runs it. The phase
   log's runtime line names it `aidev-built`. A later slot or attempt on the same
   source commit and recipe reuses that tag rather than building again (on the
   same host, with AIDEV's default host-local registry).
3. **No commit touched the paths**: the pinned `environment.image` runs.

`Dockerfile.source` compiles only what the functional suites load from C++:
libhfm (`src/hive_fork_manager/shared_lib`) and libquery_supervisor
(`src/query_supervisor`), with what they link from `hive` (hive_protocol, fc). Its
builder is the `ci-base-image` stage of `Dockerfile` (the CI toolchain image pinned
by digest, plus `scripts/setup_ubuntu.sh --dev`), configured as CI's
`scripts/build.sh` does (Release, Ninja, mainnet). The final stage is the pinned
image with both libraries overwritten in place, keeping the base's file names so
the base's extension files still load them, and its entrypoint cleared. hived and
the rest of the image stay the pinned base's. libhfm is also built for the testnet
(`BUILD_HIVE_TESTNET=ON`) and kept in `/home/hived/aidev/testnet-libhfm/` with the
hash of its `shared_lib` sources, for the haf-system suite (*The candidate's libhfm*),
and so are the testnet hived and the tools the system tests drive, in
`/home/hived/aidev/testnet-hived/` (*The candidate's hived*); the testnet image has the
same Ubuntu, PostgreSQL and boost as the base.

Because the image is reused by source commit, the recipe reads only source paths:
`CMakeLists.txt`, `cmake/`, `common_includes/`, `src/`, `hive/` and the two
`setup_ubuntu.sh` scripts. It installs no extension SQL (`*.sql` is excluded), so the
image's extension SQL stays the base's and may declare C functions the candidate's libhfm
no longer has; the suites install the candidate's own before anything creates the extension. The root `CMakeLists.txt` adds `tests/`, which
is not a source path, so the build configures with an empty stand-in. The `hive`
submodule reaches the context because AIDEV checks out a candidate worktree with
its submodules; the build fails at once, as the candidate's build failure, when
`hive/` is empty. A step that fails on the candidate's sources is
`source_image_build_failed` and goes to a fix round; a build that cannot run at all
(daemon, registry, the 3600 s build bound outside a `RUN`/`COPY` step) is
`unverifiable_runtime`.

Build time, against aidev's 3600 s bound on `docker build`: on steem-11 (32 cores),
with both `FROM` images already pulled, 177 s with no layer cache (84 s for
`setup_ubuntu.sh --dev`, 90 s to configure and compile the two libraries); about
90 s once the toolchain layer is cached, since any source change reruns the
compile; 1 s when nothing changed. A host that has neither image first pulls the
3.6 GB toolchain image and the pinned base. Those times predate the testnet libhfm,
whose configure and compile (libhfm with hive_protocol and fc) come on top and were
not timed separately. The testnet hived and tools come on top of that: on steem-11
at a load of about 21, with the earlier layers cached and an empty compiler cache,
their step took 500 s (887 ninja steps, RocksDB included) and the whole build 504 s;
the binaries add about 450 MB to the image.

To build it by hand:

```bash
docker build --build-arg BASE_IMAGE="$(grep -o 'registry[^"]*aidev-tests@sha256:[0-9a-f]*' .aidev/project.yaml)" \
    -f .aidev/runtime/Dockerfile.source -t haf-source .
```

### The pinned base (`environment.image`)

The HAF image `hive/haf:7683c547` (#567's 7683c547, aidev/integration b89b0e74) with its entrypoint cleared,
pinned by digest: what case 3 runs, the base case 2 builds on, and what the by-hand
run above uses. Its hived, PostgreSQL and extension layout reach every slot, so
re-pin it when those should follow `develop` (and when the base's Ubuntu or
PostgreSQL changes, re-pin the builder `FROM` in `Dockerfile.source` with it, so the
libraries are built against the same system): re-pin the `FROM` to that commit's
`hive/haf:<commit>` image, rebuild and re-pin **in the same commit** (and the
`haf_system` image's `FROM` to the same commit's `hive/haf/testnet` image, *The
haf-system suite*):

```bash
.aidev/runtime/build.sh --push   # registry digest if aidev-<input hash> exists, else build + push
# put the printed repo@sha256:<digest> into project.yaml environment.image
```

`AIDEV_IMAGE_CACHE_BY_REGION` (`region=host:port` pairs) builds through a pull-through
registry cache near the build host; unset, it builds straight from
`registry.gitlab.syncad.com`.

## The shared HAF service (`sandbox.shared.haf`)

A persistent PostgreSQL that holds the 5M replay of a HAF version and gives each
test run, from any session, its own copy-on-write clone of it. It is declared
under `sandbox.shared.haf` in `project.yaml`, defined in `shared-haf.compose.yml`
and implemented in `shared-haf/`. A dedicated session, `haf-shared`, hosts it; the
service runs on that session's host (`aidev session list`; currently
steem-3.syncad.com):

```bash
aidev session create haf-shared --host <ZFS 2.4+ host> --remote git@gitlab.syncad.com:hive/haf.git \
    --target-branch aidev/integration --shared-service haf
```

Consumers declare `sandbox.external: [{name: haf, provider: "haf/haf"}]`, connect
to `$AIDEV_EXTERNAL_HAF_HOST:$AIDEV_EXTERNAL_HAF_PORT` as `haf_shared_consumer`
(no password, no secret), and per run:

```sql
-- in database haf_shared
select haf_shared.clone_run_database('<run id>');   -- returns run_<run id>; connect to it
select haf_shared.drop_run_database('<run id>');    -- when done
select * from haf_shared.health();                  -- HAF commit, template head block, live clones
```

A run id is 1-48 of `[a-z0-9_-]`. The clone is owned by the consumer, who is a
`hive_applications_owner_group` member inside it.

**Access.** Over TCP only `haf_shared_consumer` can log in, only to `haf_shared`
and `run_*` databases, and only from fleet addresses, where it is trusted
without a password: `192.168.3.0/24`, `192.168.5.0/24` and `192.168.6.0/24`
(the sites' LANs), `100.64.0.0/10` (the inter-site VPN: it carries only fleet
traffic between the site gateways, so a consumer at another site, e.g. a PL
pull host reaching a US provider, arrives with a source address in it), and
`172.16.0.0/12` (connections from the provider host itself arrive through
docker's NAT). The data is public chain data, so the VPN is trusted like the
LANs; what either can do is create and drop clones. The rules are the `haf`
service's `PG_ACCESS`, which replaces the image's own trust rule; the shared
hivemind service (hive/hivemind) keeps a copy of the same list, so a range
added here is added there too.

**App roles.** Installing a HAF app creates cluster-wide roles, which the
consumer may not do (PostgreSQL checks `CREATEROLE` before noticing the role
exists). The provider creates them instead: `shared-haf/app-roles/` holds one
SQL file per consumer app, which `serve.sh` applies as `postgres` on every start,
before serving. Each creates the app's roles idempotently and makes
`haf_shared_consumer` (and `haf_admin`) a member of the app's owner role, so they
survive a reseed or a new version. Every run shares them; an app's roles are the
same across its versions:

- `app-roles/hafah.sql`: HAfAH's `hafah_owner` and `hafah_user`;
- `app-roles/btracker.sql`: balance_tracker's `btracker_owner` and `btracker_user`;
- `app-roles/reptracker.sql`: reputation_tracker's `reptracker_owner` and
  `reptracker_user`;
- `app-roles/l2_framework.sql`: l2_framework's `l2_framework_owner` and
  `l2_framework_user`;
- `app-roles/hafbe.sql`: haf_block_explorer's `hafbe_owner` and `hafbe_user`,
  members of hafah's, btracker's and reptracker's owner and user roles above,
  and `hafbe_user` also of `l2_framework_user`;
- `app-roles/haf_stats.sql`: haf_stats' `haf_stats_owner` and `haf_stats_user`
  (NOINHERIT, in no HAF group);
- `app-roles/haf_fyp.sql`: haf_fyp's `haf_fyp_owner` and `haf_fyp_user` (in no
  HAF group, which haf_fyp's install asserts).

An app's roles may be members of another app's, so `serve.sh` applies the files
in the explicit order of its `app_roles` list (hafbe after hafah, btracker,
reptracker and l2_framework), and refuses to serve when `app-roles/` or
`app-grants/` holds a file that list does not name.

An app whose user role is NOINHERIT (or in no HAF group) gets no HAF data through
group membership: its install grants the role its reads per database, which the
consumer cannot do in a clone, as it holds no grant option on `hafd` and `hive`.
Nor can the consumer grant itself writes to `hafd` tables, which an app's tests
may need. `shared-haf/app-grants/` holds those per-database grants, one SQL file
per app that needs them, which `serve.sh` applies as `postgres` in `haf_template` on every
start, after the freeze (briefly allowing connections to it), so every later clone
of any version carries them; clones made before stay as they are:

- `app-grants/haf_stats.sql`: `USAGE` on `hafd` and `hive`, `SELECT` on all their
  tables and `EXECUTE` on all functions in `hive`, to `haf_stats_owner` and
  `haf_stats_user` (the `hafd`/`hive` block of haf_stats' `db/builtin_roles.sql`);
- `app-grants/hafbe.sql`: `INSERT` on `hafd.blocks` and `hafd.operations` and
  `UPDATE` on `hafd.hive_state`, to `haf_shared_consumer`, so haf_block_explorer's
  tavern-mock gate step can load CI's mock blocks (91000001 and up) into its
  clone, as its `tests/mocks/install_mock_data.sh` does in CI (hafbe#208). Being
  applied in `haf_template` only, they reach the run clones, never
  `haf_block_log`;
- `app-grants/btracker.sql`: `INSERT` on `hafd.custom_json_types`, `hafd.accounts`
  and `hafd.applied_hardforks`, and `USAGE` on the identity sequence of
  `hafd.custom_json_types.id`, to `haf_shared_consumer`, so balance_tracker's
  tavern-mock gate step can load CI's mock data into its clone, as its
  `tests/mocks/install_mock_data.sh` does in CI (balance_tracker#168), together
  with the writes `app-grants/hafbe.sql` grants. Likewise applied in
  `haf_template` only, never `haf_block_log`.

To install an app in its clone, the consumer (the clone's owner) first
grants the app's roles the database:

```sql
-- in run_<run id>, as haf_shared_consumer
-- HAfAH:
grant create, connect on database run_<run id> to hafah_owner, hafah_user;
-- haf_block_explorer (with balance_tracker, reputation_tracker and l2_framework):
grant create, connect on database run_<run id> to hafbe_owner, hafbe_user, btracker_owner, btracker_user, reptracker_owner, reptracker_user, l2_framework_owner, l2_framework_user;
-- haf_stats:
grant create, connect on database run_<run id> to haf_stats_owner, haf_stats_user;
-- haf_fyp:
grant create, connect on database run_<run id> to haf_fyp_owner, haf_fyp_user;
```

then runs the app's install as the consumer, skipping its own role-creation step
(HAfAH: `scripts/install_app.sh` without `db/builtin_roles.sql`;
haf_block_explorer: `scripts/install_app.sh` without the `db/builtin_roles.sql`
of itself, balance_tracker, reputation_tracker and l2_framework, installing
l2_framework's `l2` schema as `l2_framework_owner`; haf_stats and haf_fyp: their
`db/builtin_roles.sql` also makes per-database grants and assertions, so their
installs need a step the consumer can run in place of it; haf_stats' grants are in
`app-grants/`). A new consumer app
adds its file to `app-roles/` (and, if it needs per-database grants, to
`app-grants/`) and to `serve.sh`'s `app_roles`, after the apps whose roles
it depends on, and restarts the service.

**How it works.** Both services run the plain `hive/haf` image of the served
version, pinned by digest (`HAF_IMAGE`); `HAF_VERSION`, its full HAF commit,
names the version's directory in the data root. The one-shot `seed` service
(`seed.sh`) refuses a data root that is not ZFS and, on the first start of a
version, builds the cluster by replaying the first 5,000,000 blocks of
`$HAF_SHARED_DATA_ROOT/block_log_5m/block_log` in that image, as CI's
`prepare_haf_data` does (`docker/config_5M.ini`, `--replay-blockchain
--stop-at-block=5000000`). It works in `<version>.partial` on a copy of the
block log (a free block clone; the block log itself is never written), checks
that PostgreSQL shut down cleanly and that `haf_block_log` is at head block
5,000,000, relinks the tablespace relative to `pgdata` (`../../tablespace`, as in
CI's replay caches), keeps only `haf_db_store` and only then moves it to
`$HAF_SHARED_DATA_ROOT/<version>/haf_db_store`. An interrupted replay leaves only
the partial directory, which the next start removes and redoes. Later starts
find the cluster and exit at once; with neither the cluster nor the block log
`seed` fails, naming the missing path. `haf` starts only once `seed` has
succeeded, with that directory bind-mounted directly at the image's
`/home/hived/datadir/haf_db_store`. It must not be a symlink: the image's
`setup_postgres.sh` compares the tablespace's resolved location with the
unresolved expected path, aborting when they differ. `start.sh` (the `haf` entrypoint) checks the
mount, sets `file_copy_method = clone`, sizes PostgreSQL's memory (below) and runs the HAF entrypoint with
`serve.sh` as its maintenance script. `serve.sh` installs
`admin.sql` into the `haf_shared` database, applies `app-roles/`, and once per version freezes
`haf_template`, a clone of `haf_block_log` with its head block recorded, that
no one may connect to. `haf_block_log` itself stays connectable because the
entrypoint checks and updates the extension in it on every start. Clones are
`CREATE DATABASE run_<id> TEMPLATE haf_template STRATEGY FILE_COPY` through a
`dblink` loopback (CREATE/DROP DATABASE cannot run in a function). Every 5 minutes
a reaper drops clones older than `HAF_SHARED_RUN_TTL` (6 hours), and `run_*`
databases no run is registered for. A drop (by a consumer or the reaper)
first terminates the clone's connections and gives up after 2 minutes, raising
`object_in_use` with the backends that may block it: DROP DATABASE waits for
every backend of the cluster, and one waiting for a vanished client inside COPY
FROM STDIN never answers. The server's TCP keepalives (`shared-haf/postgresql.conf`)
end such a backend within about a minute.

**Memory.** The service runs under the dev-stack container's memory limit (5.5 GB
with no swap on steem-18), which AIDEV assigns per host and stack; the image's
`shared_buffers = 16GB` exceeds it. Shared buffers are charged to the container's
cgroup as they are touched and cannot be reclaimed, so past the limit the kernel
OOM-kills a backend, and the crash recovery empties the UNLOGGED tables of every
clone. On every start `start.sh` therefore reads `/sys/fs/cgroup/memory.max`
(`MemTotal` when the container has no limit) and writes
`haf_postgresql_conf.d/60-haf-shared-memory.conf`, sized from that limit but
from at most 5.5 GB (`sizing_bound_mb`). AIDEV also changes the limit of a
running container (steem-18's fixture went from 5.5 GB to 40 GB without a
restart), and shared memory cannot shrink without one: sized from a 40 GB limit,
`shared_buffers` would be 10GB, and a later in-place decrease back to 5.5 GB
would bring the OOM back. Sizing from the smallest limit the container may be
lowered to keeps the shared memory under any limit it is given while it runs,
without restarting PostgreSQL under its consumers. A larger limit leaves its
excess to the kernel's page cache, which serves the clones' reads and, unlike
shared buffers, is reclaimed when the limit drops. AIDEV has no way to declare a
memory floor for a shared service; if the dev-stack's smallest limit falls
below 5.5 GB, lower `sizing_bound_mb` with it.

| setting | share of the sizing limit | floor | at 5.5 GB and above |
|---|---|---|---|
| `shared_buffers` | 1/4 | 256MB | 1408MB |
| `effective_cache_size` | 1/2 | 512MB | 2816MB |
| `work_mem` | 1/128 | 4MB | 44MB |
| `maintenance_work_mem` | 1/16 | 64MB | 352MB |
| `autovacuum_work_mem` | 1/4 of `maintenance_work_mem` | 16MB | 88MB |

`shared-haf/postgresql.conf` fixes `wal_buffers = 16MB` (the image's 512MB is
shared memory too) and bounds parallelism to `max_parallel_workers = 4`, 2 per
gather and 2 per index build, as every worker takes its own `work_mem`. At 5.5 GB
shared memory is about 1.45 GB, leaving about 4.1 GB to backends: e.g. four
consumers' queries each running three processes with two hash nodes
(`hash_mem_multiplier = 2`) take about 2.1 GB, an index build 352MB and the five
autovacuum workers at most 440MB. The settings take effect when the `haf`
container restarts (its entrypoint is `start.sh`), with the scripts of the hosting
session's checkout; `docker logs` shows the limit, the sizing limit and `shared_buffers` it chose,
and inside the container
`psql -c 'show shared_buffers'` and `cat /sys/fs/cgroup/memory.max` confirm them.

AIDEV runs `docker compose` inside the session's worker container against the
host's docker daemon, which resolves bind sources on the host. The `shared-haf/`
bind therefore reads the checkout through `${AIDEV_HOST_CHECKOUT}` (the checkout's
path as the daemon sees it), not a relative `./shared-haf`, which would name a
worker-side path the daemon would create as an empty directory. With
`AIDEV_HOST_CHECKOUT` unset the compose file refuses to resolve.

**Host setup (once, on the `haf-shared` session's host).** The data root must be
a dataset on a pool with `feature@block_cloning`, which needs ZFS 2.4+
(steem-9/steem-17's 2.2.2 cannot clone); that is what qualifies a host. The pool
may be a file vdev. The data root also holds the 5M block log every version is
replayed from (1,684,661,073 bytes). No credential is provisioned: consumers are
trusted by source address (above).

```bash
sudo zfs create <pool>/aidev-shared-haf              # steem-3: tank/aidev-shared-haf, mounted at /haf-pool/aidev-shared-haf
sudo mkdir -p <data root>/block_log_5m
sudo curl -o <data root>/block_log_5m/block_log https://gtg.openhive.network/get/blockchain/block_log.5M
```

**Finding the running service.** Live changes, such as applying an `app-roles/`
or `app-grants/` file without a restart, need the `haf` container. On the
session's host it is the `hive/haf` container whose name ends in `-haf-1`
(other stacks there may run the same image):

```bash
aidev session list | grep haf-shared                 # the host
ssh <host> 'docker ps --format "{{.Names}} {{.Image}}" | grep "hive/haf:"'
# e.g. aidev-devstack-2b7c74563c165c01-haf-1 registry.gitlab.syncad.com/hive/haf:<tag>@sha256:<digest>
ssh <host> 'docker exec -i -u postgres <container> psql -X -v ON_ERROR_STOP=1 -d postgres' < shared-haf/app-roles/<app>.sql
```

An `app-grants/` file goes to `haf_template` instead, which refuses connections:
allow them around it as `serve.sh` does.

**Changing the served version.** Set `HAF_IMAGE` in `project.yaml` to the
`registry.gitlab.syncad.com/hive/haf:<tag>@sha256:<digest>` image of the version,
pinned by digest (the registry deletes old tags, so the digest is what keeps it
pullable), and `HAF_VERSION` to the full HAF commit that image was built from
(the pipeline's `HAF_COMMIT`). The service restarts on its own when its
definition changes, and only then (aidev `docs/operations/project-service-stacks.md`,
*Shared services*): every 5 minutes a hosting session resyncs its branch to the
target, and when the tip it lands changes the governed `sandbox.shared.haf`
declaration, `shared-haf.compose.yml`, or a path the service builds from or
bind-mounts (`shared-haf/`, `docker/config_5M.ini`), the session restarts the
service on that tip. Any other push leaves a running service where it is. A
change under `shared-haf/` or to `docker/config_5M.ini` alone restarts the
service as a compose change does: every hosting session restarts its fixture on
its next resync, dropping the run clones it holds (#497, a change only to
`shared-haf/start.sh`, restarted all three at 15:16-15:21Z on 2026-11-18), so it
needs no paired compose edit. `start.sh` removes stale PostgreSQL socket lock
files on every start (#497), so a restarted service comes back up. A pin
change is such a change too, so landing it restarts the fixture on every hosting
session with no manual step: #426's promote landed at about 23:34Z on 2026-11-10,
and `haf-shared`, `haf-shared-alleghany` and `haf-shared-pl` were serving the new
image by 23:47-23:55Z. The restart ends every consumer's connections, and the
new version is served from its own cluster, so every running clone is gone for
its run; promote a pin change at a time you choose, when no consumer's run
depends on its clone, and tell the consumers. The new version is replayed beside
the old one, whose directory can be destroyed once nothing uses it.

The replay fits inside `readiness_timeout` (1800 s, AIDEV's ceiling): on session24.pl
(32 cores, ZFS on NVMe) the whole seed of 17c8606f took about 6 minutes. A slower host
can seed the version by hand first, with the service's own script, image and mounts;
the service then finds it seeded:

```bash
docker run --rm --entrypoint /aidev/shared-haf/seed.sh \
    -e HAF_VERSION=<version> -e HAF_SHARED_ROOT=/haf-shared -e PG_ACCESS= \
    -v <data root>:/haf-shared \
    -v <checkout>/.aidev/shared-haf:/aidev/shared-haf:ro \
    -v <checkout>/docker/config_5M.ini:/aidev/config_5M.ini:ro \
    <HAF_IMAGE>
```

To serve two versions at once,
add a second service of the same shape with its own port name.

## The published HAF image (`publish:`)

CI runs no pipeline for `aidev/integration`, so AIDEV publishes the HAF instance
image itself: after every promote it pushes `registry.gitlab.syncad.com/hive/haf:<sha8>`
for the landed commit and moves `hive/haf:integration` to it (aidev
`docs/operations/project-release.md`, *Publishing*). The build is the one CI's
`haf_image_build` runs through `scripts/ci-helpers/build_instance.sh` (target
`instance`, mainnet, PostgreSQL 18), logged in as `hive-registry` (aidev-bot's
login, a project secret). The testnet, mirrornet and pg17 images still come from CI.

AIDEV builds from a `git archive` export with the submodules filled in and no
`.git`. `cmake/git_export_revision.cmake` then answers the revisions HAF and hive
read from git: HAF's from the `AIDEV_COMMIT_SHA` build argument (so the
`hive_fork_manager` version is the commit's, as in CI), each submodule's from
`.aidev-submodules`, and hived's revision date from `AIDEV_COMMIT_DATE`. It also
gives each submodule a `.git` that holds only `HEAD`, which is enough for hive's
own `git rev-parse HEAD` on RocksDB. A tree with `.git` builds exactly as before.

The image declares `inputs`, the paths the Dockerfile builds it from. A promote
that touches none of them (only `tests/`, `docs/`, `.aidev/`, `.gitlab-ci.yml`
and so on) builds nothing and tags the previous digest as the new `:<sha8>`
(`reused-unchanged` in the promote's publish record). That image keeps the
commit it was built from in `HAF_COMMIT`, its revision label and its extension
version. Resolve it by tag, not by label.
