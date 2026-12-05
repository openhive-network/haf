# Sourced, from the checkout's root, by .aidev/fetch-candidate-libhfm.sh and
# fetch-candidate-hived.sh, which run on the host: the per-commit source images
# AIDEV builds from .aidev/runtime/Dockerfile.source in this host's docker daemon.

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
