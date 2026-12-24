# Open WebUI (the slim build) without a shell or a package manager, on Google's
# distroless base.
#
# Open WebUI doesn't sign its images, so this doesn't start from one. It builds
# from the source of a release, named by its commit, the way upstream's own
# Dockerfile does with USE_SLIM=true: every npm and Python package is checked
# against the hashes in Open WebUI's lock files. Its code and its branding are
# unchanged (LICENSE, clause 4).
#
# Build:  docker buildx build -t hardened-open-webui webui
# .github/workflows/webui.yml moves SOURCE_COMMIT, WEBUI_RELEASE and BASE,
# Dependabot the node and python images.
ARG SOURCE_COMMIT=dd63cdd5ee1124ca10ac73bdea8fae7744dc5be5
ARG WEBUI_RELEASE=v0.14.3
ARG BASE=gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd

FROM scratch AS source
ARG SOURCE_COMMIT
# BuildKit checks the commit's hash; a tag could be moved.
ADD https://github.com/open-webui/open-webui.git#${SOURCE_COMMIT} /

FROM node:22-alpine@sha256:83d923b3c7447fd998cbada9d918d67f64efc7375a104f4ce681f0e8cd496400 AS frontend
WORKDIR /app
ENV USE_SLIM=true ONNXRUNTIME_NODE_INSTALL_CUDA=skip CYPRESS_INSTALL_BINARY=0 NODE_OPTIONS=--max-old-space-size=6144
COPY --from=source /package.json /package-lock.json ./
RUN npm ci --force --no-audit --no-fund
COPY --from=source / .
ARG SOURCE_COMMIT
ENV APP_BUILD_HASH=${SOURCE_COMMIT}
RUN npm run build && find build -type f -name '*.map' -delete

FROM python:3.12-slim-trixie@sha256:df5f432ededef71dda688441d1e57f631b2427541ac6cce5cf65da41745d3f76 AS app
# 1: take the newest Debian packages (needs deb.debian.org). CI does.
ARG DEBIAN_UPGRADE=0
RUN if [ "$DEBIAN_UPGRADE" = 1 ]; then apt-get update -q && apt-get upgrade -qy; fi
COPY --from=source /backend/requirements-slim.lock /tmp/
RUN pip install --no-cache-dir --no-deps --require-hashes --only-binary :all: --root-user-action ignore -r /tmp/requirements-slim.lock
COPY --from=source /backend/open_webui /app/backend/open_webui
COPY --from=source /CHANGELOG.md /package.json /LICENSE /LICENSE_HISTORY /LICENSE_NOTICE /app/
COPY --from=frontend /app/build /app/build
COPY start.py data.py /app/
COPY assemble.py /tmp/
RUN python -m compileall -q /app/backend/open_webui && python /tmp/assemble.py /out

FROM ${BASE}
COPY --from=app /out /
COPY --from=app --chown=65532:65532 /data /app/backend/data
ARG SOURCE_COMMIT WEBUI_RELEASE
ARG HARDENED_VERSION=dev
LABEL org.opencontainers.image.source=https://github.com/benheise/hardened-litellm \
      org.opencontainers.image.title=hardened-open-webui \
      org.opencontainers.image.description="Unofficial minimal build of Open WebUI; not made or endorsed by Open WebUI Inc." \
      org.opencontainers.image.version=${HARDENED_VERSION} \
      org.opencontainers.image.licenses=LicenseRef-Open-WebUI
ENV PATH=/usr/local/bin:/usr/bin \
    HOME=/tmp \
    LANG=C.UTF-8 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    ENV=prod \
    DOCKER=true \
    USE_SLIM_DOCKER=true \
    STATIC_DIR=/tmp/static \
    TIKTOKEN_ENCODING_NAME=cl100k_base \
    TIKTOKEN_CACHE_DIR=/app/backend/data/cache/tiktoken \
    SCARF_NO_ANALYTICS=true \
    DO_NOT_TRACK=true \
    ANONYMIZED_TELEMETRY=false \
    WEBUI_BUILD_HASH=${SOURCE_COMMIT} \
    WEBUI_RELEASE=${WEBUI_RELEASE} \
    HARDENED_VERSION=${HARDENED_VERSION}
WORKDIR /app/backend
USER 65532:65532
EXPOSE 8080/tcp
VOLUME /app/backend/data
ENTRYPOINT ["/usr/local/bin/python3", "/app/start.py"]
