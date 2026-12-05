#!/usr/bin/env bash
# Puts the candidate's testnet hived and tools into test-results/testnet-hived/,
# where .aidev/run-haf-system.sh runs them from, unless the suite image's pinned
# hived was built from this tree's hived inputs (candidate_hived_needed in
# .aidev/haf-system-change.sh) or hfm_functional has handed them over in this
# workspace (.aidev/README.md, The candidate's hived). Part of
# the haf_system suite's `prepare` step (.aidev/prepare-haf-system.sh), which aidev
# runs on the host, where docker is; the suite's container has neither docker nor
# a compiler. It first records whether the pinned hived is older than the tree's
# (record_pinned_hived_verdict), which git cannot tell in that container.
#
# Does nothing when the pinned hived is the tree's own (the suite runs it), or
# when test-results/testnet-hived/ already holds binaries built from this tree's
# sources. Otherwise it tries, in order:
#
# 1. The closest local source image of HEAD or an ancestor
#    (`<registry>/aidev-runtime/haf-source:<source commit>-<recipe>`, built from
#    .aidev/runtime/Dockerfile.source; at most HFM_FETCH_MAX_IMAGES, default 5,
#    tried, without pulling) whose /home/hived/aidev/testnet-hived/sources.sha256
#    is this tree's hash.
# 2. CI's testnet images (source-images.sh), which hold the same programs in
#    /home/hived/bin/ but no sources hash: the full slot's runtime is CI's
#    `hive/haf:<commit[:8]>` image when CI built one, and that image has no
#    testnet hived. Only commits of HEAD that changed CI's source paths and whose
#    hived compiled inputs (hived_inputs) are HEAD's are tried, newest first, at
#    most HFM_FETCH_MAX_IMAGES, and only when the working tree's are HEAD's. An
#    image not on the host is pulled (bounded by HFM_FETCH_PULL_TIMEOUT). Its
#    programs are copied only when the commit it was built from (its
#    org.opencontainers.image.revision label) is in this checkout and has the
#    working tree's hived compiled inputs; they are then recorded under this
#    tree's sources hash.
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
ci_image_dir=/home/hived/bin
programs=(hived cli_wallet get_dev_key compress_block_log block_log_util op_body_filter)
max_images="${HFM_FETCH_MAX_IMAGES:-5}"
say() { echo "fetch-candidate-hived: $*" >&2; }
# shellcheck source=.aidev/haf-system-change.sh
source .aidev/haf-system-change.sh
# shellcheck source=.aidev/source-images.sh
source .aidev/source-images.sh

record_pinned_hived_verdict || say "could not record the pinned hived's verdict in $pinned_hived_verdict"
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

# hand_over DIR ORIGIN: installs DIR (bin/ and sources.sha256, built from this
# tree's sources) as $dest and exits
hand_over() {
    mkdir -p test-results
    rm -rf "$dest" \
        && echo "$2, at $(git rev-parse HEAD)" > "$1/origin" \
        && mv "$1" "$dest" \
        || { say "could not write $dest"; exit 1; }
    say "copied the candidate's testnet hived from $2 into $dest"
    exit 0
}

tried=0
declare -A seen=()
while read -r _ id ref; do
    [ -z "${seen[$id]:-}" ] || continue
    seen[$id]=1
    [ "$tried" -lt "$max_images" ] || break
    tried=$((tried + 1))
    copy_out "$ref" "$image_dir" "$work/out" && [ -x "$work/out/bin/hived" ] \
        && [ "$sources" = "$(cat "$work/out/sources.sha256" 2>/dev/null)" ] || continue
    hand_over "$work/out" "$ref ($id)"
done < <(local_source_images)

if [ "$tried" -eq 0 ]; then
    local_result="no local aidev-runtime/haf-source:<commit>-<recipe> image of HEAD or an ancestor"
else
    local_result="none of the $tried closest local aidev-runtime/haf-source images of an ancestor of HEAD was built from them"
fi

# try_ci_image REF: copies REF's programs to $work/out/bin and prints the image's
# id and the commit it was built from; otherwise prints why not and fails
try_ci_image() {
    local ref="$1" id revision differ=0 program
    id="$(ci_image_id "$ref")" || { echo "$id"; return 1; }
    revision="$(ci_image_revision "$id")"
    [ -n "$revision" ] || { echo "no org.opencontainers.image.revision label"; return 1; }
    hived_inputs_differ "$revision" || differ=$?
    case "$differ" in
        0) echo "built from $revision, whose hived compiled inputs are not the working tree's"; return 1 ;;
        2) echo "built from $revision, which this checkout does not have"; return 1 ;;
    esac
    rm -rf "$work/out" && mkdir "$work/out" \
        && copy_out "$id" "$ci_image_dir" "$work/out/bin" || { echo "could not copy $ci_image_dir out of it"; return 1; }
    for program in "${programs[@]}"; do
        [ -x "$work/out/bin/$program" ] || { echo "no $ci_image_dir/$program in it"; return 1; }
    done
    echo "$sources" > "$work/out/sources.sha256" || { echo "could not write its sources hash"; return 1; }
    echo "$id $revision"
}

ci_tried=()
if ! hived_inputs_differ HEAD; then
    while read -r commit; do
        hived_inputs_differ "$commit" HEAD && continue
        [ "${#ci_tried[@]}" -lt "$max_images" ] || break
        ref="$ci_repository:${commit:0:8}"
        if outcome="$(try_ci_image "$ref")"; then
            say "$ref: ${commit:0:8} and HEAD have the same hived compiled inputs; the image was built from ${outcome#* }"
            hand_over "$work/out" "$ref ${outcome%% *} (built from ${outcome#* })"
        fi
        ci_tried+=("$ref: $outcome")
    done < <(ci_source_commits)
    if [ "${#ci_tried[@]}" -eq 0 ]; then
        ci_result="no CI testnet image tried: no recent commit of HEAD that changed CI's source paths has HEAD's hived compiled inputs"
    else
        ci_result="none of the CI testnet images of commits with HEAD's hived compiled inputs had them ($(IFS=';'; echo "${ci_tried[*]}"))"
    fi
else
    ci_result="CI testnet images not tried: the working tree's hived compiled inputs differ from HEAD's, so no commit's image was built from them"
fi

result="$local_result; $ci_result"
if [ "$needed" -eq 2 ]; then
    say "$candidate_hived_reason, and no testnet hived built from this tree's sources ($sources) is here ($result): haf_system runs its image's pinned hived"
    exit 0
fi
say "missing testnet hived: $candidate_hived_reason, but nothing built from this tree's sources ($sources) is here to hand to haf_system at HEAD ($(git rev-parse --short HEAD)): $result; \`aidev test run --slot full --suite hfm_functional\` in an aidev-built source image leaves it in $dest"
exit 1
