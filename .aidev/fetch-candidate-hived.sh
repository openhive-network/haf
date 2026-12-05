#!/usr/bin/env bash
# Puts the candidate's testnet hived and tools into test-results/testnet-hived/,
# where .aidev/run-haf-system.sh runs them from, unless the suite image's pinned
# hived was built from this tree's hived inputs (candidate_hived_needed in
# .aidev/haf-system-change.sh) or hfm_functional has handed them over in this
# workspace (.aidev/README.md, The candidate's hived). Part of
# the haf_system suite's `prepare` step (.aidev/prepare-haf-system.sh), which aidev
# runs on the host, where docker is; the suite's container has neither docker nor
# a compiler.
#
# Does nothing when the pinned hived is the tree's own (the suite runs it), or
# when test-results/testnet-hived/ already holds binaries built from this tree's
# sources. Otherwise it copies /home/hived/aidev/testnet-hived/
# out of the closest local source image of HEAD or an ancestor
# (`<registry>/aidev-runtime/haf-source:<source commit>-<recipe>`, built from
# .aidev/runtime/Dockerfile.source; at most HFM_FETCH_MAX_IMAGES, default 5, tried,
# without pulling) whose sources.sha256 is this tree's hash.
#
# Exit 0: the binaries are there (test-results/testnet-hived/origin names the image
# and the commit), or the pinned hived is the tree's own. Exit 1: the change touches
# hived's compiled inputs and nothing built from this tree was found,
# with what was tried on stderr, so the suite does not run (a prepare failure)
# rather than test the change on a hived that is not its own. When the change does
# not touch them, but the tree's differ from the pinned hived's or that cannot be
# told, a missing build is reported and the suite runs the pinned hived.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

dest=test-results/testnet-hived
image_dir=/home/hived/aidev/testnet-hived
max_images="${HFM_FETCH_MAX_IMAGES:-5}"
say() { echo "fetch-candidate-hived: $*" >&2; }
# shellcheck source=.aidev/haf-system-change.sh
source .aidev/haf-system-change.sh
# shellcheck source=.aidev/source-images.sh
source .aidev/source-images.sh

needed=0; candidate_hived_needed || needed=$?
if [ "$needed" -eq 1 ]; then
    say "$candidate_hived_reason: haf_system runs its image's pinned hived"
    exit 0
fi
sources="$(hived_sources_hash)"
if [ -x "$dest/bin/hived" ] && [ "$sources" = "$(cat "$dest/sources.sha256" 2>/dev/null)" ]; then
    say "$dest already holds the candidate's testnet hived"
    exit 0
fi
command -v docker > /dev/null || { say "no docker CLI here: run this on the host"; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tried=0
declare -A seen=()
while read -r _ id ref; do
    [ -z "${seen[$id]:-}" ] || continue
    seen[$id]=1
    [ "$tried" -lt "$max_images" ] || break
    tried=$((tried + 1))
    copy_out "$ref" "$image_dir" "$work/out" && [ -x "$work/out/bin/hived" ] \
        && [ "$sources" = "$(cat "$work/out/sources.sha256" 2>/dev/null)" ] || continue
    mkdir -p test-results
    rm -rf "$dest" \
        && echo "$ref ($id), at $(git rev-parse HEAD)" > "$work/out/origin" \
        && mv "$work/out" "$dest" \
        || { say "could not write $dest"; exit 1; }
    say "copied the candidate's testnet hived from $ref into $dest"
    exit 0
done < <(local_source_images)

if [ "$tried" -eq 0 ]; then
    result="no local aidev-runtime/haf-source:<commit>-<recipe> image of HEAD or an ancestor"
else
    result="none of the $tried closest local aidev-runtime/haf-source images of an ancestor of HEAD was built from them"
fi
if [ "$needed" -eq 2 ]; then
    say "$candidate_hived_reason, and no testnet hived built from this tree's sources ($sources) is here ($result): haf_system runs its image's pinned hived"
    exit 0
fi
say "missing testnet hived: $candidate_hived_reason, but nothing built from this tree's sources ($sources) is here to hand to haf_system at HEAD ($(git rev-parse --short HEAD)): $result; \`aidev test run --slot full --suite hfm_functional\` in an aidev-built source image leaves it in $dest"
exit 1
