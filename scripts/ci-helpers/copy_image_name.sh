#! /bin/bash
set -euo pipefail

print_help () {
cat <<-EOT
  Usage: $0 IMAGE TARGET

  Adds the name TARGET (<repository>:<tag>) to IMAGE (<repository>:<tag>), an
  image already in the registry. The manifest is copied on the registry side, so
  TARGET has IMAGE's digest; exits non-zero when it cannot be added or differs.
  A TARGET with a differing digest is reported, not removed.
  Requires docker buildx and a registry login.
EOT
}

if [[ $# -ne 2 || -z "$1" || -z "$2" ]]; then
  print_help >&2
  exit 2
fi

IMAGE="$1"
TARGET="$2"

image_digest () {
  docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}'
}

SOURCE_DIGEST=$(image_digest "$IMAGE")
echo "Adding ${TARGET} to ${IMAGE}@${SOURCE_DIGEST}"

# By default imagetools wraps a plain image manifest in a new index, which has another digest
docker buildx imagetools create --prefer-index=false --tag "$TARGET" "${IMAGE%:*}@${SOURCE_DIGEST}"

TARGET_DIGEST=$(image_digest "$TARGET")
if [[ "$TARGET_DIGEST" != "$SOURCE_DIGEST" ]]; then
  echo "ERROR: ${TARGET} has digest ${TARGET_DIGEST}, expected ${SOURCE_DIGEST} of ${IMAGE}" >&2
  exit 1
fi
echo "${TARGET} has digest ${TARGET_DIGEST}"
