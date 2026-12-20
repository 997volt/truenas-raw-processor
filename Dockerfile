# syntax=docker/dockerfile:1
#
# Pinned RawTherapee version + checksum.  To move to another RawTherapee
# release, update both arguments and re-test profiles/look.pp3 against the new
# version (RawTherapee PP3 files carry a version number).
ARG RAWTHERAPEE_VERSION=5.13
ARG RAWTHERAPEE_SHA256=746a3509a234804c3a5f66649006ac29ac67f193a8559d2297357949a890b097

# Ubuntu 24.04 (amd64) pinned for reproducible builds; the AppImage needs a
# reasonably recent glibc and was tested with this base.
FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18 AS fetch

ARG RAWTHERAPEE_VERSION
ARG RAWTHERAPEE_SHA256

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# Download the official RawTherapee AppImage, verify it, and extract it.  Only
# the command-line binary is used at runtime; the extracted tree also carries
# RawTherapee's own rtdata (camera profiles, lens data) and licence files.
RUN set -eux; \
    url="https://github.com/RawTherapee/RawTherapee/releases/download/${RAWTHERAPEE_VERSION}/RawTherapee_${RAWTHERAPEE_VERSION}_x86_64_release.AppImage"; \
    curl -fsSL --retry 3 -o /tmp/rawtherapee.AppImage "$url"; \
    echo "${RAWTHERAPEE_SHA256}  /tmp/rawtherapee.AppImage" | sha256sum -c -; \
    chmod 0755 /tmp/rawtherapee.AppImage; \
    cd /tmp; \
    /tmp/rawtherapee.AppImage --appimage-extract >/dev/null; \
    mv /tmp/squashfs-root /opt/rawtherapee; \
    rm -f /tmp/rawtherapee.AppImage

FROM ubuntu:24.04@sha256:b70dd3c4c01054b2d52f59986b17a9b070612a0a8eee1bc8a8dde885bd120e18 AS runtime

ARG RAWTHERAPEE_VERSION
LABEL org.opencontainers.image.title="truenas-raw-processor" \
      org.opencontainers.image.description="Watches an inbox and develops Sony ARW files to JPEG with RawTherapee" \
      org.opencontainers.image.source="https://github.com/997volt/truenas-raw-processor" \
      com.github.rawtherapee.version="${RAWTHERAPEE_VERSION}"

ENV DEBIAN_FRONTEND=noninteractive \
    HOME=/data/.work/home \
    RT_SETTINGS=/data/.work/rt-settings \
    RT_PROFILE=/app/profiles/look.pp3

# libexpat1 is the only non-base library observed to be needed by
# rawtherapee-cli in this base image.  tini forwards signals to the watcher.
RUN apt-get update \
    && apt-get install -y --no-install-recommends bash coreutils findutils util-linux libexpat1 tini \
    && rm -rf /var/lib/apt/lists/*

COPY --from=fetch /opt/rawtherapee /opt/rawtherapee
COPY process.sh /app/process.sh
COPY profiles/look.pp3 /app/profiles/look.pp3

RUN chmod 0755 /app/process.sh \
    && chmod -R a+rX /opt/rawtherapee \
    && ln -s /opt/rawtherapee/usr/bin/rawtherapee-cli /usr/local/bin/rawtherapee-cli \
    && (rawtherapee-cli -h 2>&1 || true) | grep -q '^RawTherapee, version'

WORKDIR /app

# Data layout inside the container:
#   /data/in      inputs (ARW), copied here over SMB
#   /data/out     finished JPEGs, named <stem>.jpg
#   /data/.work   private render/home/settings/log state

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/app/process.sh"]
