# The image AIDEV runs this project's checks in (`environment.image` in
# .aidev/project.yaml): the HAF image itself, so the functional tests run against
# the PostgreSQL, extension layout and libhfm the project ships. Only the
# entrypoint is cleared, so AIDEV's argv (.aidev/run-checks.sh …) runs as given;
# run-checks.sh starts PostgreSQL through /home/hived/docker_entrypoint.sh.
#
# Base: hive/haf:7683c547 — the CI image of #567's 7683c547 (aidev/integration
# b89b0e74; hive 1.28.10), the commit of the haf_system suite's testnet base
# (Dockerfile.system); re-pin both together. Its libhfm carries the L2 C functions
# l2_transaction_digest / l2_pubkey_to_bytea (hive/haf#370). Re-pin when the base
# should follow develop (a C++ change only reaches these checks through a new
# base). Build with
# .aidev/runtime/build.sh.
FROM registry.gitlab.syncad.com/hive/haf:pin-7683c547@sha256:797eb9c5c011da60da85a4220e82cea399caec8d823d0fbccc3d338f8d9d606b

ENTRYPOINT []
CMD ["bash"]
