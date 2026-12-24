# Open WebUI (the slim build) without a shell or a package manager, on nothing
# but the Wolfi (Chainguard) packages it needs.
#
# Open WebUI doesn't sign its images, so this doesn't start from one. It builds
# from the source of a release, named by its commit, the way upstream's own
# Dockerfile does with USE_SLIM=true: every npm and Python package is checked
# against the hashes in Open WebUI's lock files. Its code and its branding are
# unchanged (LICENSE, clause 4).
#
# Build:  docker buildx build -t hardened-open-webui -f webui/Dockerfile .
# .github/workflows/webui.yml moves SOURCE_COMMIT, WEBUI_RELEASE and BASE,
# Dependabot the node image.
ARG SOURCE_COMMIT=dd63cdd5ee1124ca10ac73bdea8fae7744dc5be5
ARG WEBUI_RELEASE=v0.14.3
ARG BASE=cgr.dev/chainguard/wolfi-base@sha256:0832f44406b8c9adac5783a829e2cae1daa7a7f32f56e61135f13151995385fc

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

FROM ${BASE} AS app
# Builder stage only; the final image runs as 65532.
# hadolint ignore=DL3002
USER 0
# apk checks each package's signature. Open WebUI supports Python 3.12 at most.
# The base pins its own packages to exact versions, which would hold back updates.
RUN sed -i 's/=.*//' /etc/apk/world && apk upgrade --no-cache && apk add --no-cache python-3.12 py3.12-pip libstdc++ tzdata
COPY --from=source /backend/requirements-slim.lock /tmp/build/
RUN python3.12 -m venv --without-pip /app/venv \
 && python3.12 -m pip --python /app/venv/bin/python install --no-cache-dir --no-deps --require-hashes --only-binary :all: \
      --root-user-action ignore -r /tmp/build/requirements-slim.lock \
 && find /app/venv/bin -mindepth 1 ! -name 'python*' -delete
COPY --from=source /backend/open_webui /app/backend/open_webui
COPY --from=source /CHANGELOG.md /package.json /LICENSE /LICENSE_HISTORY /LICENSE_NOTICE /app/
COPY --from=frontend /app/build /app/build
COPY webui/start.py webui/data.py /app/
# Root owns the application, so the running process can't change it even
# without a read-only filesystem. Only the data folder is the process's own.
RUN python3.12 -m compileall -q /app/backend/open_webui \
 && chown -R 0:0 /app && chmod -R a+rX,go-w /app \
 && mkdir /app/backend/data && chown 65532:65532 /app/backend/data \
 && rm -rf /tmp/* /root/.cache
# Last, because it removes the shell and apk itself. The package database
# stays, so scanners still see every package.
COPY image/finish.py /finish.py
RUN ["/usr/bin/python3.12", "/finish.py", "ca-certificates-bundle", "libstdc++", "python-3.12", "tzdata", "wolfi-baselayout"]

FROM scratch
COPY --from=app / /
ARG SOURCE_COMMIT WEBUI_RELEASE
ARG HARDENED_VERSION=dev
LABEL org.opencontainers.image.source=https://github.com/benheise/hardened-litellm \
      org.opencontainers.image.title=hardened-open-webui \
      org.opencontainers.image.description="Unofficial minimal build of Open WebUI; not made or endorsed by Open WebUI Inc." \
      org.opencontainers.image.version=${HARDENED_VERSION} \
      org.opencontainers.image.licenses=LicenseRef-Open-WebUI
ENV PATH=/app/venv/bin:/usr/bin \
    HOME=/tmp \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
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
ENTRYPOINT ["/app/venv/bin/python", "/app/start.py"]
