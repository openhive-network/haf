#!/usr/bin/env bash
# The haf_system suite's `prepare` step (.aidev/project.yaml), run by aidev on the
# host before the suite: hands the suite what its container cannot fetch or build
# itself, the candidate's testnet libhfm (.aidev/fetch-candidate-libhfm.sh) and,
# for a change to hived's compiled inputs, its testnet hived
# (.aidev/fetch-candidate-hived.sh). Runs both, and fails when either does.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

rc=0
.aidev/fetch-candidate-libhfm.sh || rc=1
.aidev/fetch-candidate-hived.sh || rc=1
exit "$rc"
