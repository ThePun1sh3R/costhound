# costhound's official release binary on a minimal base: no shell, no package
# manager, runs as the nonroot user. scripts/docker-image.sh builds one image
# per architecture from the release binaries (no build steps run inside).
# BASE is the multi-arch index, pinned by digest; scripts/docker-image.sh
# passes the digest of one architecture's image from that same index.
ARG BASE=gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
FROM ${BASE}
ARG VERSION=dev
LABEL org.opencontainers.image.source="https://github.com/ThePun1sh3R/costhound" \
      org.opencontainers.image.url="https://costhound.dev" \
      org.opencontainers.image.description="Read-only cloud waste finder for AWS, Azure and Google Cloud" \
      org.opencontainers.image.version="${VERSION}"
COPY costhound /usr/local/bin/costhound
ENTRYPOINT ["/usr/local/bin/costhound"]
