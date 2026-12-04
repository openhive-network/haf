# syntax=docker/dockerfile:1.6
# Base docker file having defined environment for build and run of HAF instance.
# docker buildx build --progress=plain --target=ci-base-image --tag registry.gitlab.syncad.com/hive/haf/ci-base-image$CI_IMAGE_TAG --file Dockerfile .
# To be started from cloned haf source directory.
ARG CI_REGISTRY_IMAGE=registry.gitlab.syncad.com/hive/haf/
ARG POSTGRES_VERSION=18
# Oldest PostgreSQL minor release the images accept, per supported major. Each
# stage that installs PostgreSQL from pgdg gets the selected value as
# POSTGRES_MINOR_VERSION (see the *-pg<major> stages below), so bumping it
# invalidates the cached install layers and the next build reinstalls from pgdg;
# the build fails if pgdg serves an older minor. Selected by stage rather than
# passed as its own build-arg because hive's build_instance.sh, which CI builds
# through, forwards only POSTGRES_VERSION.
ARG POSTGRES_18_MINOR_VERSION=18.7
ARG POSTGRES_17_MINOR_VERSION=17.12
ARG CI_IMAGE_TAG=ubuntu26.04-pg${POSTGRES_VERSION}-1

ARG BUILD_IMAGE_TAG
ARG IMAGE_TAG_PREFIX

# ON builds the shared-library variant on hive's (HIVE_BUILD_SHARED_LIBS): thin executables, with the shared libraries
# they and HAF's PostgreSQL modules load in /home/hived/bin/lib. Unset (the default) or OFF builds the static image.
ARG HIVE_BUILD_SHARED_LIBS

FROM registry.gitlab.syncad.com/hive/hive/minimal-runtime:ubuntu26.04-1 AS minimal-runtime-pg18
ARG POSTGRES_18_MINOR_VERSION
ENV POSTGRES_MINOR_VERSION=${POSTGRES_18_MINOR_VERSION}

FROM registry.gitlab.syncad.com/hive/hive/minimal-runtime:ubuntu26.04-1 AS minimal-runtime-pg17
ARG POSTGRES_17_MINOR_VERSION
ENV POSTGRES_MINOR_VERSION=${POSTGRES_17_MINOR_VERSION}

FROM minimal-runtime-pg${POSTGRES_VERSION} AS minimal-runtime-base

ARG POSTGRES_VERSION
ARG PIP_INDEX_URL
ARG PIP_TRUSTED_HOST
ENV PIP_INDEX_URL=${PIP_INDEX_URL}
ENV PIP_TRUSTED_HOST=${PIP_TRUSTED_HOST}
ENV PATH="/home/hived/.local/bin:$PATH"

SHELL ["/bin/bash", "-c"]

USER root
WORKDIR /usr/local/src
COPY ./hive/scripts/openssl.conf /usr/local/src/hive/scripts/openssl.conf
COPY ./hive/scripts/setup_ubuntu.sh /usr/local/src/hive/scripts/
COPY ./scripts/setup_ubuntu.sh /usr/local/src/scripts/

# Install auto-apt-proxy for automatic apt caching proxy detection (safe no-op when no proxy available)
RUN apt-get update && apt-get install -y --no-install-recommends auto-apt-proxy && rm -rf /var/lib/apt/lists/*

# create required accounts (single hived user with sudo, UID 1000)
RUN bash -x ./scripts/setup_ubuntu.sh --hived-account="hived" && rm -rf /var/lib/apt/lists/*
# install postgres (Python 3.14 is the system python3 on Ubuntu 26.04)
RUN apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y postgresql-common gnupg curl ca-certificates && \
    /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y && \
    apt-get update && \
    DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y python3 python3-venv python3-pip postgresql-${POSTGRES_VERSION} postgresql-${POSTGRES_VERSION}-pgvector postgresql-plpython3-${POSTGRES_VERSION} libpq5 \
                                                                              libboost-chrono1.90.0 libboost-context1.90.0 libboost-filesystem1.90.0 libboost-thread1.90.0 busybox netcat-openbsd && \
    # Add BeautifulSoup for hivesense preprocessing posts (3.1MB)
    DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y python3-bs4 python3-lxml && \
    # Install Tokenizers (~48MB) for hivesense
    python3 -m pip install --target /usr/lib/python3/dist-packages --break-system-packages tokenizers pysbd base58 && \
    # Install ParadeDB pg_search extension for BM25 search.
    # Must be the resolute build: the noble .deb links libicuuc.so.74, which
    # does not exist on 26.04 (ICU 76) - the package installs but
    # CREATE EXTENSION fails with "could not load library" (hivemind#340).
    curl -L "https://github.com/paradedb/paradedb/releases/download/v0.25.3/postgresql-${POSTGRES_VERSION}-pg-search_0.25.3-1PARADEDB-resolute_amd64.deb" -o /tmp/pg_search.deb && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y /tmp/pg_search.deb && \
    rm /tmp/pg_search.deb && \
    apt-get remove -y gnupg curl && \
    apt-get autoremove -y && \
    busybox --install -s && \
    ./scripts/setup_ubuntu.sh --check-postgres-version

FROM minimal-runtime-base AS pgcron-builder

ARG POSTGRES_VERSION

# Install the build tools and dev packages needed to build pg_cron.
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential git postgresql-${POSTGRES_VERSION} postgresql-server-dev-${POSTGRES_VERSION} && \
    /usr/local/src/scripts/setup_ubuntu.sh --check-postgres-version

# Clone the pg_cron repository, pinned to a release tag: unpinned master broke the build when
# upstream added an unconditional -lintl (for mingw64) to SHLIB_LINK, which doesn't exist as a
# standalone library on glibc systems.
WORKDIR /tmp
RUN git clone --depth 1 --branch v1.6.7 https://github.com/citusdata/pg_cron.git

# Build and "install" pg_cron to a temporary location (using DESTDIR).
WORKDIR /tmp/pg_cron

RUN make && make install DESTDIR=/pgcron

FROM minimal-runtime-base AS minimal-runtime

ARG POSTGRES_VERSION

# Copy the built pg_cron library and extension files into the appropriate directories.
# Use RUN --mount instead of COPY to support variable substitution in source paths.
RUN --mount=from=pgcron-builder,source=/pgcron,target=/tmp/pgcron \
    cp /tmp/pgcron/usr/lib/postgresql/${POSTGRES_VERSION}/lib/pg_cron.so /usr/lib/postgresql/${POSTGRES_VERSION}/lib/ && \
    cp /tmp/pgcron/usr/share/postgresql/${POSTGRES_VERSION}/extension/pg_cron* /usr/share/postgresql/${POSTGRES_VERSION}/extension/

# change the UID and GID to match the ones postgres is assigned in our non-minimal runtime
RUN (chown -Rf --from=postgres 105 / || true) && (chown -Rf --from=:postgres :109 / || true) && usermod -u 105 postgres && groupmod -g 109 postgres

USER hived:users
RUN mkdir -p /home/hived/tokenizer-files
RUN python3 -c "\
from huggingface_hub import snapshot_download; \
snapshot_download(\
  repo_id='intfloat/multilingual-e5-base', \
  local_dir='/home/hived/tokenizer-files/e5-base', \
  allow_patterns=['tokenizer.json']\
); \
snapshot_download(\
  repo_id='jinaai/jina-embeddings-v5-text-small', \
  local_dir='/home/hived/tokenizer-files/jina-v5-small', \
  allow_patterns=['tokenizer.json']\
)"
USER root

RUN usermod -a -G users -c "PostgreSQL daemon account" postgres

RUN useradd -r -s /usr/sbin/nologin -b /nonexistent -c "HAF maintenance service account" -U haf_maintainer

USER hived
WORKDIR /home/hived

FROM registry.gitlab.syncad.com/hive/common-ci-configuration/ci-base-image-ubuntu:ubuntu26.04-pg18-2 AS ci-base-image-pg18
ARG POSTGRES_18_MINOR_VERSION
ENV POSTGRES_MINOR_VERSION=${POSTGRES_18_MINOR_VERSION}

FROM registry.gitlab.syncad.com/hive/common-ci-configuration/ci-base-image-ubuntu:ubuntu26.04-pg18-2 AS ci-base-image-pg17
ARG POSTGRES_17_MINOR_VERSION
ENV POSTGRES_MINOR_VERSION=${POSTGRES_17_MINOR_VERSION}

FROM ci-base-image-pg${POSTGRES_VERSION} AS ci-base-image

ARG POSTGRES_VERSION
ENV POSTGRES_VERSION=${POSTGRES_VERSION}
ENV PATH="/home/hived/.local/bin:$PATH"

SHELL ["/bin/bash", "-c"]

USER root
WORKDIR /usr/local/src
COPY ./hive/scripts/openssl.conf /usr/local/src/hive/scripts/openssl.conf
COPY ./hive/scripts/setup_ubuntu.sh /usr/local/src/hive/scripts/
COPY ./scripts/setup_ubuntu.sh /usr/local/src/scripts/

# Install development packages (haf_admin already exists in ci-base-image)
RUN ./scripts/setup_ubuntu.sh --dev --hived-account="hived" \
  && rm -rf /var/lib/apt/lists/*

# Install user packages (faketime, websocat, poetry) as hived
# Run as root to avoid sudo issues, then switch to hived for the build stage
WORKDIR /home/hived
RUN HOME=/home/hived /usr/local/src/scripts/setup_ubuntu.sh --user && \
    chown -R hived:users /home/hived

USER hived

FROM ci-base-image AS build

ARG BUILD_HIVE_TESTNET=OFF
ENV BUILD_HIVE_TESTNET=${BUILD_HIVE_TESTNET}

ARG ENABLE_SMT_SUPPORT=OFF
ENV ENABLE_SMT_SUPPORT=${ENABLE_SMT_SUPPORT}

ARG HIVE_CONVERTER_BUILD=OFF
ENV HIVE_CONVERTER_BUILD=${HIVE_CONVERTER_BUILD}

ARG HIVE_LINT=OFF
ENV HIVE_LINT=${HIVE_LINT}

ARG HIVE_BUILD_SHARED_LIBS
ENV HIVE_BUILD_SHARED_LIBS=${HIVE_BUILD_SHARED_LIBS:-OFF}

ARG HIVE_SUBDIR=.
ENV HIVE_SUBDIR=${HIVE_SUBDIR}

ARG SCCACHE_REDIS=""
ENV SCCACHE_REDIS=${SCCACHE_REDIS}

ENV HAF_SOURCE_DIR="/home/hived/source/${HIVE_SUBDIR}"

USER hived
WORKDIR /home/hived

SHELL ["/bin/bash", "-c"]

# Get everything from cwd as sources to be built.
COPY --chown=hived:users . /home/hived/source

# The commit a source tree exported without .git (AIDEV's publish) is of, read by cmake/git_export_revision.cmake.
ARG AIDEV_COMMIT_SHA
ARG AIDEV_COMMIT_DATE

RUN <<-EOF
  set -e

  # If SCCACHE_REDIS is empty, unset it so sccache uses local disk cache
  # instead of trying to connect to Redis with a malformed URL
  if [ -z "${SCCACHE_REDIS}" ]; then
    unset SCCACHE_REDIS
  fi

  INSTALLATION_DIR="/home/hived/bin"
  mkdir -p "${INSTALLATION_DIR}"

  # hive's build.sh puts the shared variant's libraries in ${INSTALLATION_DIR}/lib, where HAF's PostgreSQL modules,
  # installed in PostgreSQL's own directory, are linked to find them.
  SHARED_LIBS_ARGS=()
  if [ "${HIVE_BUILD_SHARED_LIBS}" = "ON" ]; then
    SHARED_LIBS_ARGS=( --cmake-arg="-DHIVE_BUILD_SHARED_LIBS=ON" --cmake-arg="-DHAF_SHARED_LIBRARY_DIR=${INSTALLATION_DIR}/lib" )
  fi

  "${HAF_SOURCE_DIR}/scripts/build.sh" --haf-source-dir="${HAF_SOURCE_DIR}" --haf-binaries-dir="./build" \
  --cmake-arg="-DBUILD_HIVE_TESTNET=${BUILD_HIVE_TESTNET}" \
  --cmake-arg="-DENABLE_SMT_SUPPORT=${ENABLE_SMT_SUPPORT}" \
  --cmake-arg="-DHIVE_CONVERTER_BUILD=${HIVE_CONVERTER_BUILD}" \
  --cmake-arg="-DHIVE_LINT=${HIVE_LINT}" \
  "${SHARED_LIBS_ARGS[@]}" \
  --flat-binary-directory="${INSTALLATION_DIR}" \
  --clean-after-build

  # Show sccache statistics to verify distributed caching is working
  if command -v sccache &> /dev/null; then
    echo "=== sccache statistics ==="
    sccache --show-stats || true
  fi

  # Files already owned by hived (we're running as hived)

  # Group the executables the instance stage copies, one directory per image layer, by what
  # makes them change: fc/RocksDB, hive, HAF code, hived. Copying a directory gives the target
  # directory the source directory's mtime, and the files keep theirs, so with every mtime fixed
  # a layer's digest depends only on the executables' contents, not on when they were built.
  IMAGE_BIN_DIR="/home/hived/image-bin"
  mkdir -p "${IMAGE_BIN_DIR}/fc" "${IMAGE_BIN_DIR}/hive" "${IMAGE_BIN_DIR}/haf" "${IMAGE_BIN_DIR}/hived"
  ln "${INSTALLATION_DIR}/get_dev_key" "${INSTALLATION_DIR}/sst_dump" "${IMAGE_BIN_DIR}/fc/"
  ln "${INSTALLATION_DIR}/cli_wallet" "${INSTALLATION_DIR}/block_log_util" "${INSTALLATION_DIR}/compress_block_log" "${IMAGE_BIN_DIR}/hive/"
  if [ "${HIVE_CONVERTER_BUILD}" = "ON" ]; then
    ln "${INSTALLATION_DIR}/blockchain_converter" "${IMAGE_BIN_DIR}/hive/"
  fi
  ln "${INSTALLATION_DIR}/op_body_filter" "${IMAGE_BIN_DIR}/haf/"
  ln "${INSTALLATION_DIR}/hived" "${IMAGE_BIN_DIR}/hived/"

  # The shared variant's libraries, in groups of their own ahead of the executables': the third-party ones (those the
  # build did not make), then hive's, which change with the hive submodule. HAF's own libraries join HAF's executables:
  # sql_serializer's, and hive_utilities', which embeds HAF's revision for hived --version. Only the libraries the
  # image's executables (as installed, next to lib/) and HAF's PostgreSQL modules load, as their sonames: lib/ also
  # holds the modules themselves (installed in PostgreSQL's directory) and the libraries of the tests the build made.
  if [ "${HIVE_BUILD_SHARED_LIBS}" = "ON" ]; then
    mapfile -t loaded_libraries < <(
      find "${IMAGE_BIN_DIR}" -type f -printf "${INSTALLATION_DIR}/%f\\n" \
        | xargs ldd "${INSTALLATION_DIR}/lib/libhfm-"*.so "${INSTALLATION_DIR}/lib/libquery_supervisor.so" \
        | awk -v lib_dir="${INSTALLATION_DIR}/lib/" '$2 == "=>" && index($3, lib_dir) == 1 { print $1 }' | sort -u)
    mkdir -p "${IMAGE_BIN_DIR}/third-party/lib" "${IMAGE_BIN_DIR}/hive-lib/lib" "${IMAGE_BIN_DIR}/haf/lib"
    for name in "${loaded_libraries[@]}"; do
      case "${name}" in
        libsql_serializer_plugin.so|libhive_utilities.so) group=haf ;;
        *) if [ -e "/home/hived/build/lib/${name}" ]; then group=hive-lib; else group=third-party; fi ;;
      esac
      cp -L "${INSTALLATION_DIR}/lib/${name}" "${IMAGE_BIN_DIR}/${group}/lib/"
    done
  fi
  find "${IMAGE_BIN_DIR}" -exec touch -d @0 {} +
EOF

FROM minimal-runtime AS instance-base

ARG POSTGRES_VERSION

ARG BUILD_HIVE_TESTNET=OFF
ENV BUILD_HIVE_TESTNET=${BUILD_HIVE_TESTNET}

ARG ENABLE_SMT_SUPPORT=OFF
ENV ENABLE_SMT_SUPPORT=${ENABLE_SMT_SUPPORT}

ARG HIVE_CONVERTER_BUILD=OFF
ENV HIVE_CONVERTER_BUILD=${HIVE_CONVERTER_BUILD}

ARG HIVE_LINT=OFF
ENV HIVE_LINT=${HIVE_LINT}

ENV BUILD_IMAGE_TAG=${BUILD_IMAGE_TAG:-:ubuntu26.04-pg${POSTGRES_VERSION}-1}

ARG P2P_PORT=2001
ENV P2P_PORT=${P2P_PORT}

ARG WS_PORT=8090
ENV WS_PORT=${WS_PORT}

ARG HTTP_PORT=8091
ENV HTTP_PORT=${HTTP_PORT}

ARG HIVE_SUBDIR=.
ENV HIVE_SUBDIR=${HIVE_SUBDIR}

ENV HAF_SOURCE_DIR="/home/hived/source/${HIVE_SUBDIR}"

# Environment variable which allows to override default postgres access specification in pg_hba.conf
ENV PG_ACCESS="host    haf_block_log     haf_app_admin    172.0.0.0/8    trust\nhost    all     pghero    172.0.0.0/8    trust"

ENV POSTGRES_VERSION=${POSTGRES_VERSION}

ENV PGDATABASE=haf_block_log

ENV HAF_SOURCE_DIR="/home/hived/source/${HIVE_SUBDIR}"

SHELL ["/bin/bash", "-c"]

USER hived
RUN mkdir -p /home/hived/hive_base_config/faketime/src/ && \
    sudo mkdir -p /usr/local/lib/faketime

USER hived
WORKDIR /home/hived

RUN mkdir -p /home/hived/bin && \
    mkdir /home/hived/shm_dir && \
    mkdir /home/hived/wal_dir && \
    mkdir /home/hived/datadir && \
    chown -Rc hived:users /home/hived/

# The shared variant's library groups come first, each in a layer of its own: they change least often. Only a
# build that sets HIVE_BUILD_SHARED_LIBS has these layers (a stage name cannot be ON's or OFF's uppercase), so the
# default image is as before; the wildcards match nothing, and the layers are empty, when it is set to OFF.
FROM instance-base AS instance-base-with-libraries
COPY --from=build --chown=hived:users /home/hived/image-bin/third-party* /home/hived/bin/
COPY --from=build --chown=hived:users /home/hived/image-bin/hive-lib* /home/hived/bin/

FROM instance-base${HIVE_BUILD_SHARED_LIBS:+-with-libraries} AS instance

# Copy the executables one group per layer, least frequently changing first, so an upgrade
# downloads only the groups whose contents changed. The hive group holds blockchain_converter
# only when it is built (HIVE_CONVERTER_BUILD=ON); in the shared variant the haf group also
# holds HAF's own libraries.
COPY --from=build --chown=hived:users /home/hived/image-bin/fc/ /home/hived/bin/
COPY --from=build --chown=hived:users /home/hived/image-bin/hive/ /home/hived/bin/
COPY --from=build --chown=hived:users /home/hived/image-bin/haf/ /home/hived/bin/
COPY --from=build --chown=hived:users /home/hived/image-bin/hived/ /home/hived/bin/

COPY --from=build --chown=hived:users /home/hived/hive_base_config/faketime/src/libfaketime*.so.1 \
  /home/hived/hive_base_config/faketime/src/
COPY --from=build --chown=root:root /usr/local/lib/faketime/* /usr/local/lib/faketime/

COPY --from=build \
  /usr/share/postgresql/${POSTGRES_VERSION}/extension/* \
  /usr/share/postgresql/${POSTGRES_VERSION}/extension

COPY --from=build \
  /home/hived/build/extensions/hive_fork_manager/* \
  /usr/share/postgresql/${POSTGRES_VERSION}/extension

COPY --from=build \
  /home/hived/build/lib/libquery_supervisor.so \
  /usr/lib/postgresql/${POSTGRES_VERSION}/lib
COPY --from=build \
  /home/hived/build/lib/libhfm-* \
  /usr/lib/postgresql/${POSTGRES_VERSION}/lib

# set a variable telling the entrypoint not to try to install the extension from source, we just did it above
ENV HAF_INSTALL_EXTENSION=no

# Copy scripts, entrypoint, and config files from build stage into instance
RUN mkdir -p /home/hived/source/scripts /home/hived/source/hive/scripts /home/hived/source/docker
COPY --from=build --chown=hived:users "${HAF_SOURCE_DIR}/docker/docker_entrypoint.sh" /home/hived/
COPY --from=build --chown=hived:users "${HAF_SOURCE_DIR}/scripts/" /home/hived/source/scripts
COPY --from=build --chown=hived:users "${HAF_SOURCE_DIR}/hive/scripts/" /home/hived/source/hive/scripts
COPY --from=build --chown=hived:users "${HAF_SOURCE_DIR}/docker/ci_postgresql.conf" /home/hived/source/docker/
COPY --from=build --chown=postgres:postgres "${HAF_SOURCE_DIR}/docker/postgresql.conf" /etc/postgresql/$POSTGRES_VERSION/main/postgresql.conf
# Fix hardcoded PG version paths in postgresql.conf (cluster_name, hba_file, ident_file, pid_file)
RUN sudo sed -i "s|/18/|/${POSTGRES_VERSION}/|g; s|'18/|'${POSTGRES_VERSION}/|g" /etc/postgresql/${POSTGRES_VERSION}/main/postgresql.conf
COPY --from=build --chown=postgres:postgres "${HAF_SOURCE_DIR}/docker/pg_hba.conf" /etc/postgresql/$POSTGRES_VERSION/main/pg_hba.conf.default

COPY --from=build --chown=hived:users "${HAF_SOURCE_DIR}/docker/cron_jobs.sql" /home/hived/

# Reset HIVE_SUBDIR after copying files from build stage
ENV HIVE_SUBDIR=.
ENV DATADIR=/home/hived/datadir
# Use default location (inside datadir) of shm file. If SHM should be placed on some different device, then set it to mapped volume `/home/hived/shm_dir` and map it in docker run
ENV SHM_DIR=${DATADIR}/blockchain
ENV WAL_DIR=${DATADIR}/blockchain/haf_wal

STOPSIGNAL SIGINT

# Expose PostgreSQL port for GitLab health check (faster than hived webserver)
EXPOSE 5432

ENTRYPOINT [ "/home/hived/docker_entrypoint.sh" ]

ARG BUILD_TIME
ARG GIT_COMMIT_SHA
ARG GIT_CURRENT_BRANCH
ARG GIT_LAST_LOG_MESSAGE
ARG GIT_LAST_COMMITTER
ARG GIT_LAST_COMMIT_DATE
# What AIDEV's publish passes instead of the GIT_* arguments, which hive's build_instance.sh reads from the checkout.
ARG AIDEV_COMMIT_SHA
ARG AIDEV_COMMIT_BRANCH
ARG AIDEV_COMMIT_DATE
LABEL org.opencontainers.image.created="$BUILD_TIME"
LABEL org.opencontainers.image.url="https://hive.io/"
LABEL org.opencontainers.image.documentation="https://gitlab.syncad.com/hive/haf"
LABEL org.opencontainers.image.source="https://gitlab.syncad.com/hive/haf"
#LABEL org.opencontainers.image.version="${VERSION}"
LABEL org.opencontainers.image.revision="${GIT_COMMIT_SHA:-${AIDEV_COMMIT_SHA}}"
LABEL org.opencontainers.image.licenses="MIT"
LABEL org.opencontainers.image.ref.name="HAF Core"
LABEL org.opencontainers.image.title="Hive Application Framework (HAF) Core Image"
LABEL org.opencontainers.image.description="Runs both the PostgreSQL database server and the hived instance that feeds it blockchain data"
LABEL io.hive.image.branch="${GIT_CURRENT_BRANCH:-${AIDEV_COMMIT_BRANCH}}"
LABEL io.hive.image.commit.log_message="$GIT_LAST_LOG_MESSAGE"
LABEL io.hive.image.commit.author="$GIT_LAST_COMMITTER"
LABEL io.hive.image.commit.date="${GIT_LAST_COMMIT_DATE:-${AIDEV_COMMIT_DATE}}"
ENV HAF_COMMIT=${GIT_COMMIT_SHA:-${AIDEV_COMMIT_SHA}}
