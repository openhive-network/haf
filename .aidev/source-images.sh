# Sourced, from the checkout's root, by .aidev/fetch-candidate-libhfm.sh and
# fetch-candidate-hived.sh, which run on the host: the per-commit source images
# AIDEV builds from .aidev/runtime/Dockerfile.source in this host's docker daemon,
# and CI's testnet images (`registry.gitlab.syncad.com/hive/haf/testnet:<commit[:8]>`,
# HFM_FETCH_CI_REPOSITORY), which CI builds alongside the `hive/haf:<commit[:8]>`
# image aidev then runs instead of building a source image.

ci_repository="${HFM_FETCH_CI_REPOSITORY:-registry.gitlab.syncad.com/hive/haf/testnet}"

# copy_out IMAGE PATH DEST: copies PATH out of the local IMAGE to DEST, without pulling
copy_out() {
    local container
    rm -rf "$3"
    container="$(docker create --pull never "$1" true 2>/dev/null)" || return 1
    docker cp -q "$container:$2" "$3" > /dev/null 2>&1
    docker rm "$container" > /dev/null 2>&1
    [ -e "$3" ]
}

# "<commits from HEAD> <image id> <repository:tag>" for each local source image
# (`<registry>/aidev-runtime/haf-source:<source commit>-<recipe>`) of HEAD or an
# ancestor, closest first
local_source_images() {
    local ref id commit distance
    docker image ls --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null \
        | grep -E '/aidev-runtime/haf-source:[0-9a-f]+-[0-9a-f]+ ' \
        | while read -r ref id; do
            commit="${ref##*:}"; commit="${commit%%-*}"
            git merge-base --is-ancestor "$commit" HEAD 2>/dev/null || continue
            distance="$(git rev-list --count "$commit..HEAD" 2>/dev/null)" || continue
            printf '%s %s %s\n' "$distance" "$id" "$ref"
        done | sort -n -k1,1 -s
}

# Commits of HEAD that CI tags its images with, newest first: the last 50 that
# changed CI's source paths (scripts/ci-helpers/source-patterns.sh, plus
# tests/unit/ for testnet)
ci_source_commits() {
    local patterns
    IFS=, read -ra patterns <<< "$(scripts/ci-helpers/source-patterns.sh)"
    git rev-list --max-count=50 HEAD -- "${patterns[@]}" tests/unit/
}

# ci_image_id REF: prints the id of image REF, pulled when it is not on the host
# (bounded by HFM_FETCH_PULL_TIMEOUT seconds, default 600, and reported with the
# caller's `say`). CI's tags are mutable: callers use the id, so what they check
# and copy out is one image. Otherwise prints why not and fails.
ci_image_id() {
    local ref="$1" started err
    if ! docker image inspect "$ref" > /dev/null 2>&1; then
        timeout 60 docker manifest inspect "$ref" > /dev/null 2>&1 || { echo "not in the registry"; return 1; }
        started=$SECONDS
        err="$(timeout "${HFM_FETCH_PULL_TIMEOUT:-600}" docker pull -q "$ref" 2>&1 > /dev/null)" \
            || { echo "pull failed after $((SECONDS - started)) s: $(tail -n 1 <<< "$err")"; return 1; }
        say "pulled $ref in $((SECONDS - started)) s"
    fi
    docker image inspect --format '{{ .Id }}' "$ref" 2>/dev/null | grep . || { echo "no image id"; return 1; }
}

# ci_image_revision IMAGE: prints the commit IMAGE was built from (its
# org.opencontainers.image.revision label), nothing when it has none
ci_image_revision() {
    docker image inspect --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' "$1" 2>/dev/null
}
