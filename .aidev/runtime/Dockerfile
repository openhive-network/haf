# The image AIDEV runs this project's checks in (`environment.image` in
# .aidev/project.yaml): the HAF image itself, so the functional tests run against
# the PostgreSQL, extension layout and libhfm the project ships. Only the
# entrypoint is cleared, so AIDEV's argv (.aidev/run-checks.sh …) runs as given;
# run-checks.sh starts PostgreSQL through /home/hived/docker_entrypoint.sh.
#
# Base: hive/haf:af18c3a1 — the CI image of aidev/integration af18c3a1 (#552; not
# on develop yet), the commit of the haf_system suite's testnet base
# (Dockerfile.system); re-pin both together. Its libhfm carries the L2 C functions
# l2_transaction_digest / l2_pubkey_to_bytea (hive/haf#370). Re-pin when the base
# should follow develop (a C++ change only reaches these checks through a new
# base). Build with
# .aidev/runtime/build.sh.
FROM registry.gitlab.syncad.com/hive/haf@sha256:3840a3966e464044be6cf2aae2db05a5f52dbe3e9b48401687bab543b1e339d6

ENTRYPOINT []
CMD ["bash"]
