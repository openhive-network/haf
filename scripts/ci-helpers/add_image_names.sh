#! /bin/bash
set -euo pipefail

print_help () {
cat <<-EOT
  Usage: $0 IMAGE REPOSITORY

  Adds the name this pipeline's ref publishes to an image already in the registry:
    protected tag   REPOSITORY:<tag>
    develop         REPOSITORY:latest
    master          REPOSITORY:stable
  Any other ref gets no name. The manifest is copied on the registry side, so the
  name has IMAGE's digest; exits non-zero when it cannot be added or differs.
  Reads GitLab's CI_COMMIT_TAG, CI_COMMIT_REF_PROTECTED, CI_COMMIT_BRANCH and
  CI_REGISTRY, CI_REGISTRY_USER, CI_REGISTRY_PASSWORD.
EOT
}

if [[ $# -ne 2 || -z "$1" || -z "$2" ]]; then
  print_help >&2
  exit 2
fi

IMAGE="$1"
REPOSITORY="$2"

if [[ -n "${CI_COMMIT_TAG:-}" && "${CI_COMMIT_REF_PROTECTED:-}" == "true" ]]; then
  NAME="$CI_COMMIT_TAG"
elif [[ "${CI_COMMIT_BRANCH:-}" == "develop" ]]; then
  NAME="latest"
elif [[ "${CI_COMMIT_BRANCH:-}" == "master" ]]; then
  NAME="stable"
else
  echo "This ref publishes no image name, ${IMAGE} keeps only its commit tag"
  exit 0
fi

image_digest () {
  docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}'
}

TARGET="${REPOSITORY}:${NAME}"

echo "$CI_REGISTRY_PASSWORD" | docker login -u "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY"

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
