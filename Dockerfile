# The four scripts on alpine, which brings the nsenter that steps out of the container to the machine it runs on.
# make docker passes VERSION/COMMIT from git, for the startup line; a bare `docker build .` reports "dev".
# REGISTRY is where the base image comes from: Google's mirror of Docker Hub, unless a build says otherwise.
ARG ALPINE_VERSION=3.24
ARG REGISTRY=mirror.gcr.io/library

FROM ${REGISTRY}/alpine:${ALPINE_VERSION}
ARG VERSION=dev
ARG COMMIT=unknown
# the base image trails alpine's own fixes, so take the patched packages at build time
RUN apk upgrade --no-cache
COPY zfs-sleep-pool-when-idle.sh /usr/local/share/zfs-sleep-pool-when-idle.sh
COPY schedule.sh /usr/local/share/schedule.sh
COPY trace.sh /usr/local/share/trace.sh
COPY entrypoint.sh /usr/local/share/entrypoint.sh
ENV ZFS_SLEEP_VERSION=${VERSION} ZFS_SLEEP_COMMIT=${COMMIT}
# the source label is also what ties the published image to this repository on ghcr.io
LABEL org.opencontainers.image.title="zfs-sleep-pool-when-idle" org.opencontainers.image.description="Puts a ZFS pool's spinning disks to sleep once the whole pool has been idle for a while" org.opencontainers.image.source="https://github.com/katbyte/zfs-sleep-pool-when-idle" org.opencontainers.image.version="${VERSION}" org.opencontainers.image.revision="${COMMIT}" org.opencontainers.image.licenses="AGPL-3.0-only"
ENTRYPOINT ["sh", "/usr/local/share/entrypoint.sh"]
