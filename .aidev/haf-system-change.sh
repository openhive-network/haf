# Sourced, from the checkout's root, by .aidev/haf-system-select.sh, run-haf-system.sh,
# run-checks.sh and fetch-candidate-hived.sh: the candidate's change, and whether the
# haf_system suite's hived must be built from it (.aidev/README.md, The candidate's hived).

# What hived and the tools the system tests drive are compiled from: C++ and CMake
# under src/ (sql_serializer, filter_utils' op_body_filter and what they link), the
# top-level CMake, cmake/, common_includes/ and the hive submodule.
# shellcheck disable=SC2034
hived_inputs='^(hive$|hive/|CMakeLists\.txt$|cmake/|common_includes/|src/(.*/)?CMakeLists\.txt$|src/.*\.(c|cc|cpp|cxx|h|hh|hpp|hxx|ipp|inl|cmake)$)'

# The commit the haf_system suite image's pinned hived was built from (the
# haf_revision its `hived --version` reports). Move it with the image's pin in
# .aidev/project.yaml.
pinned_hived_commit=b89b0e74ae15345b40f8d2a4ae20e87563d3f5da

# Prints the change, one path per line (`D<TAB>path` for a deleted one): the
# AIDEV_CHANGED_FILES_FILE list, else `git diff` from AIDEV_BASE_REF. Fails when
# neither is available.
changed_files() {
    if [ -n "${AIDEV_CHANGED_FILES_FILE:-}" ] && [ -f "$AIDEV_CHANGED_FILES_FILE" ]; then
        cat "$AIDEV_CHANGED_FILES_FILE"
    elif [ -n "${AIDEV_BASE_REF:-}" ] && git rev-parse --verify -q "$AIDEV_BASE_REF^{commit}" > /dev/null 2>&1; then
        git diff --no-renames --name-status "$AIDEV_BASE_REF" HEAD | awk -F'\t' '{print ($1 == "D" ? "D\t" $2 : $2)}'
    else
        return 1
    fi
}

# Exit 0 when the change touches hived's compiled inputs, 1 when it does not, 2
# when the change is unknown.
hived_change() {
    local changes line
    changes="$(changed_files)" || return 2
    while IFS= read -r line; do
        [[ "${line#D$'\t'}" =~ $hived_inputs ]] && return 0
    done <<< "$changes"
    return 1
}

# hived_inputs_differ COMMIT [OTHER]: exit 0 when hived's compiled inputs at OTHER
# (default the working tree, untracked files included) differ from those of
# COMMIT, 1 when they are the same, 2 when git cannot tell (no history of COMMIT
# here).
hived_inputs_differ() {
    local changes line
    if [ $# -gt 1 ]; then
        changes="$(git diff --no-renames --name-only "$1" "$2" 2>/dev/null)" || return 2
    else
        changes="$(git diff --no-renames --name-only "$1" 2>/dev/null && git ls-files --others --exclude-standard 2>/dev/null)" || return 2
    fi
    while IFS= read -r line; do
        [[ "$line" =~ $hived_inputs ]] && return 0
    done <<< "$changes"
    return 1
}

# Where the host-side prepare step (.aidev/fetch-candidate-hived.sh) records
# pinned_hived_stale's verdict for the suite's container, where git has no history
# of pinned_hived_commit: "<pinned_hived_commit> <hived_sources_hash> <0|1>".
pinned_hived_verdict=test-results/pinned-hived-verdict

# record_pinned_hived_verdict: writes pinned_hived_stale's verdict to
# $pinned_hived_verdict when it is 0 or 1; leaves none otherwise.
record_pinned_hived_verdict() {
    local stale=0
    rm -f "$pinned_hived_verdict"
    pinned_hived_stale || stale=$?
    [ "$stale" -ne 2 ] || return 0
    mkdir -p "$(dirname "$pinned_hived_verdict")" \
        && echo "$pinned_hived_commit $(hived_sources_hash) $stale" > "$pinned_hived_verdict"
}

# Exit 0 when hived's compiled inputs at HEAD differ from those of
# pinned_hived_commit, so the pinned hived is not this tree's: the tree's SQL may
# expect what only a newer hived does (#620: the SQL of #595 left a pinned hived
# from before it unable to rebuild hafd.account_operations' indexes). 1 when they
# are the same. When git cannot tell, the verdict recorded in
# $pinned_hived_verdict for this pin and these sources, else 2.
pinned_hived_stale() {
    local stale=0 commit sources verdict
    hived_inputs_differ "$pinned_hived_commit" HEAD || stale=$?
    [ "$stale" -eq 2 ] || return "$stale"
    read -r commit sources verdict 2>/dev/null < "$pinned_hived_verdict" || return 2
    [ "$commit" = "$pinned_hived_commit" ] && [[ "$verdict" =~ ^[01]$ ]] \
        && [ "$sources" = "$(hived_sources_hash)" ] || return 2
    return "$verdict"
}

# Exit 0 when the system tests must drive a testnet hived built from this tree:
# the change touches hived's compiled inputs (hived_change). 1 when the pinned
# hived is the tree's own. 2 when one built from the tree is preferred, and the
# pinned one runs only when none is here: the tree's hived inputs differ from the
# pinned hived's (pinned_hived_stale), whose run may then fail tests the change did
# not break, or neither can be told. Sets candidate_hived_reason to why.
candidate_hived_needed() {
    local change=0 stale=0
    hived_change || change=$?
    if [ "$change" -eq 0 ]; then
        candidate_hived_reason="the change touches hived's compiled inputs"
        return 0
    fi
    pinned_hived_stale || stale=$?
    if [ "$stale" -eq 0 ]; then
        candidate_hived_reason="this tree's hived compiled inputs differ from those of the pinned hived's commit ${pinned_hived_commit:0:8}"
    elif [ "$change" -eq 1 ] && [ "$stale" -eq 1 ]; then
        candidate_hived_reason="the change touches none of hived's compiled inputs, and the tree's are those of the pinned hived's commit ${pinned_hived_commit:0:8}"
        return 1
    else
        candidate_hived_reason="the change is unknown or git cannot compare the tree's hived compiled inputs with the pinned hived's commit ${pinned_hived_commit:0:8}"
    fi
    return 2
}

# The hash .aidev/runtime/Dockerfile.source takes of the sources it builds the
# testnet hived from: every file of its source paths but the SQL and markdown
# aidev's source_image.exclude leaves out, so a tree reusing a source commit's
# image has that image's hash.
hived_sources_hash() {
    find CMakeLists.txt cmake common_includes src hive \( -name .git -o -name __pycache__ \) -prune \
        -o -type f ! -name '*.sql' ! -name '*.md' -print0 \
        | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1
}
