# Sourced, from the checkout's root, by .aidev/haf-system-select.sh, run-haf-system.sh,
# run-checks.sh and fetch-candidate-hived.sh: the candidate's change, and whether the
# haf_system suite's hived must be built from it (.aidev/README.md, The candidate's hived).

# What hived and the tools the system tests drive are compiled from: C++ and CMake
# under src/ (sql_serializer, filter_utils' op_body_filter and what they link), the
# top-level CMake, cmake/, common_includes/ and the hive submodule.
# shellcheck disable=SC2034
hived_inputs='^(hive$|hive/|CMakeLists\.txt$|cmake/|common_includes/|src/(.*/)?CMakeLists\.txt$|src/.*\.(c|cc|cpp|cxx|h|hh|hpp|hxx|ipp|inl|cmake)$)'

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

# The hash .aidev/runtime/Dockerfile.source takes of the sources it builds the
# testnet hived from: every file of its source paths but the SQL and markdown
# aidev's source_image.exclude leaves out, so a tree reusing a source commit's
# image has that image's hash.
hived_sources_hash() {
    find CMakeLists.txt cmake common_includes src hive \( -name .git -o -name __pycache__ \) -prune \
        -o -type f ! -name '*.sql' ! -name '*.md' -print0 \
        | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1
}
