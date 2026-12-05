#!/usr/bin/env bash
# The `haf-system` suite of the `full` slot (.aidev/project.yaml): the HAF system
# tests (tests/integration/system/haf/) the candidate's change selects, run in the
# suite's own image, the testnet HAF image with the tests' Python environment
# (.aidev/runtime/Dockerfile.system).
#
#   .aidev/run-haf-system.sh [--rerun <id>...]
#
# Selects the tests with .aidev/haf-system-select.sh; when the change calls for
# none it writes a skipped case and exits 77, with the reason as its last line.
# Otherwise it runs them through the image's entrypoint, which starts PostgreSQL
# and then runs .aidev/haf-system.sh as a maintenance script, as CI's
# haf_system_tests does. The entrypoint needs the image's sudo-capable `hived`
# user (uid 1000).
#
# The tests drive the image's pinned testnet hived and tools, unless the change
# touches hived's compiled inputs (.aidev/haf-system-change.sh): then they drive
# the ones built from the candidate, handed over in test-results/testnet-hived/
# (.aidev/README.md, The candidate's hived), and when those are missing or built
# from other sources no test runs. An unknown change runs the candidate's when they
# are there and were built from this tree, else the pinned ones. Which hived ran is
# a case of its own, haf-system/hived-candidate or haf-system/hived-pinned, whose
# message names it (the candidate's: the image it came from and the commit, and its
# sources hash; the pinned: the suite image and hived's version), and is written to
# test-results/haf-system/hived.
#
# Writes test-results/haf-system/junit.xml: one case per test, named by its node
# id (reported as haf-system::test_x.py::test_y), the hived case above, plus a
# failing haf-system/<step> case when setting up failed or the run failed with no
# failing test recorded.
#
# --rerun runs only the named tests, each a reported id (with or without the
# `haf-system::`) or a pytest node id relative to tests/integration/system/haf/,
# and reports to test-results/haf-system/rerun/<n>/, as .aidev/run-checks.sh
# --rerun does. A named id pytest cannot find fails the re-run.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

rerun=()
if [ $# -gt 0 ]; then
    [ "$1" = --rerun ] && [ $# -gt 1 ] || { echo "usage: $0 [--rerun <id>...]" >&2; exit 2; }
    shift
    rerun=("$@")
fi

if [ ${#rerun[@]} -eq 0 ]; then
    out="test-results/haf-system"
    rm -rf "$out"; mkdir -p "$out"
else
    mkdir -p test-results/haf-system/rerun
    n=1
    until mkdir "test-results/haf-system/rerun/$n" 2>/dev/null; do n=$((n + 1)); done
    out="test-results/haf-system/rerun/$n"
fi
out="$PWD/$out"
cases="$out/cases.tsv"; : > "$cases"
selection="$out/selection.txt"

report() {
    python3 .aidev/junit_cases.py "$out/junit.xml" haf-system "$cases"
}

if [ ${#rerun[@]} -eq 0 ]; then
    rc=0
    .aidev/haf-system-select.sh > "$selection" || rc=$?
    if [ "$rc" -eq 77 ]; then
        reason="$(tail -1 "$selection")"
        printf 'case\thaf-system/selection\tskip\t0\t%s\n' "${reason#skipped: }" >> "$cases"
        report
        echo "$reason"
        exit 77
    fi
    [ "$rc" -eq 0 ] || { echo "selecting the system tests failed (exit $rc)" >&2; exit 1; }
else
    for id in "${rerun[@]}"; do printf '%s\n' "${id#haf-system::}"; done > "$selection"
fi
echo "== selected: $(tr '\n' ' ' < "$selection")" >&2

# shellcheck source=.aidev/haf-system-change.sh
source .aidev/haf-system-change.sh
candidate_hived="$PWD/test-results/testnet-hived"
hived_dir=""
change=0; hived_change || change=$?
if [ -x "$candidate_hived/bin/hived" ] && [ "$change" -ne 1 ]; then
    sources="$(hived_sources_hash)"
    if [ "$sources" = "$(cat "$candidate_hived/sources.sha256" 2>/dev/null)" ]; then
        hived_dir="$candidate_hived"
    else
        mismatch="$candidate_hived was built from other sources ($(cat "$candidate_hived/sources.sha256" 2>/dev/null)) than this tree's ($sources)"
    fi
fi
if [ -n "$hived_dir" ]; then
    hived="the candidate's testnet hived, built from this tree's sources ($sources) by $(cat "$hived_dir/origin" 2>/dev/null || echo 'an unnamed image')"
    printf 'case\thaf-system/hived-candidate\tpass\t0\t%s\n' "$hived" >> "$cases"
elif [ "$change" -eq 0 ]; then
    hived="the change touches hived's compiled inputs, but no testnet hived built from them is in $candidate_hived${mismatch:+ ($mismatch)}: the source image of this tree (.aidev/runtime/Dockerfile.source) builds it, and the full slot's hfm_functional suite or this suite's prepare step (.aidev/prepare-haf-system.sh) hands it over"
    echo "$hived" > "$out/hived"
    printf 'case\thaf-system/hived-candidate\tfail\t0\t%s\t%s\n' "$hived" "$out/hived" >> "$cases"
    report
    echo "$hived" >&2
    exit 1
else
    version="$(timeout 60 /home/hived/bin/hived --version 2>/dev/null | tr -s '[:space:]' ' ')"
    reason="the change touches none of hived's compiled inputs"
    [ "$change" -eq 1 ] || reason="the change is unknown and no testnet hived built from this tree is in $candidate_hived${mismatch:+ ($mismatch)}"
    hived="the pinned testnet hived of the suite image ${AIDEV_SUITE_RUNTIME_IMAGE:-(the image: of haf_system in .aidev/project.yaml)}, ${version:-version unknown}: $reason"
    printf 'case\thaf-system/hived-pinned\tpass\t0\t%s\n' "$hived" >> "$cases"
fi
echo "$hived" > "$out/hived"
echo "== hived: $hived" >&2

t0=$SECONDS
rc=0
if [ "$(id -u)" != 1000 ] || ! sudo -n true 2>/dev/null; then
    echo "the HAF entrypoint needs the image's sudo-capable hived user (uid 1000); running as uid $(id -u)" > "$out/run.log"
    rc=1
else
    # CI's PG_ACCESS_LOCAL_TRUST (.gitlab-ci.yml): the tests connect as haf_admin through 127.0.0.1
    PG_ACCESS=$'local all all trust\nhost all all 127.0.0.1/32 trust\nhost all all ::1/128 trust' \
    HAF_SYSTEM_OUT="$out" HAF_SYSTEM_SELECTION="$selection" HAF_SYSTEM_JOBS="${HAF_SYSTEM_JOBS:-4}" \
    HAF_SYSTEM_HIVED_DIR="${hived_dir:+$hived_dir/bin}" \
        /home/hived/docker_entrypoint.sh --execute-maintenance-script="$PWD/.aidev/haf-system.sh" \
        > "$out/run.log" 2>&1 < /dev/null || rc=$?
fi
[ -f "$out/haf-system.tsv" ] && cat "$out/haf-system.tsv" >> "$cases"
if [ "$rc" -ne 0 ]; then
    tail -40 "$out/run.log" >&2
    if ! grep -q $'\tfail\t' "$cases"; then
        printf 'case\thaf-system/run\tfail\t%s\texit %s\t%s\n' "$((SECONDS - t0))" "$rc" "$out/run.log" >> "$cases"
    fi
fi
report
echo "== $(grep -c $'\tpass\t' "$cases") passed, $(grep -c $'\tfail\t' "$cases") failed" >&2
exit "$rc"
