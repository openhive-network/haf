#! /bin/bash
set -euo pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"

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

echo "$CI_REGISTRY_PASSWORD" | docker login -u "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY"

"$SCRIPTPATH/copy_image_name.sh" "$IMAGE" "${REPOSITORY}:${NAME}"
