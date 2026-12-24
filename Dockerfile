# LiteLLM without a shell, a package manager or the parts this gateway doesn't
# use, on nothing but the Wolfi (Chainguard) packages it needs.
#
# It starts from LiteLLM's own image, whose signature CI verifies first, and
# not from source: the code is what LiteLLM released, apart from two small
# changes to its database client (image/patch.py). The build removes things,
# applies newer Wolfi packages, and copies the rest into an empty image.
#
# Build:  docker buildx build -t hardened-litellm .
# UPSTREAM is moved by .github/workflows/build.yml.
ARG UPSTREAM=docker.io/litellm/litellm@sha256:bbd6a42197374609fba9da8ca2e4a48d96cae2c60662d94ecd4627fe3481bec3

FROM ${UPSTREAM} AS slim
# Builder stage only; the final image runs as 65532.
# hadolint ignore=DL3002
USER 0
# 1: take the newest Wolfi packages (needs packages.wolfi.dev). CI does.
ARG WOLFI_UPGRADE=0
# The base image pins its packages to exact versions; without that, "upgrade"
# would change nothing.
RUN if [ "$WOLFI_UPGRADE" = 1 ]; then sed -i 's/=.*//' /etc/apk/world && apk upgrade --no-cache; fi

COPY image/prune.py image/patch.py /tmp/build/
# Optional integrations, all loaded only when their feature is configured:
# Datadog and Pyroscope profiling, CloudZero/FOCUS cost export (polars), the
# granian and gunicorn servers (uvicorn is the default), Hugging Face transfer.
RUN python /tmp/build/patch.py \
 && python /tmp/build/prune.py ddtrace pyroscope-io polars polars-runtime-32 granian gunicorn hf-xet \
 && rm -rf /opt/liteadmin /app/ui /app/gateway /app/docker-entrypoint.sh /usr/local/bin/pgbouncer /etc/nginx /tmp/* /root/.cache /root/.npm
COPY image/start.py /app/start.py
# Root owns the application, so the running process can't change it even
# without a read-only filesystem.
RUN chown -R 0:0 /app /opt/prisma /var/lib/litellm && chmod -R go-w /app /opt/prisma /var/lib/litellm

# Last, because it removes the shell and apk itself. The package database
# stays, so scanners still see every package.
COPY image/finish.py /finish.py
RUN ["/usr/bin/python3.13", "/finish.py", "ca-certificates-bundle", "libatomic", "libsndfile", "nodejs", \
     "openssl-4.0", "!libssl3", "!libcrypto3", "python-3.13", "tzdata", "wolfi-baselayout"]

FROM scratch
COPY --from=slim / /
ARG LITELLM_RELEASE_TAG=v1.114.2
ARG HARDENED_VERSION=dev
LABEL org.opencontainers.image.source=https://github.com/benheise/hardened-litellm \
      org.opencontainers.image.title=hardened-litellm \
      org.opencontainers.image.version=${HARDENED_VERSION} \
      org.opencontainers.image.licenses=MIT
ENV PATH=/app/.venv/bin:/usr/local/bin:/usr/bin \
    HOME=/app \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    PYTHONPATH=/app \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    LITELLM_NON_ROOT=true \
    LITELLM_RELEASE_TAG=${LITELLM_RELEASE_TAG} \
    HARDENED_VERSION=${HARDENED_VERSION} \
    PRISMA_BINARY_CACHE_DIR=/opt/prisma/binaries \
    PRISMA_CLI_PATH=/opt/prisma/binaries/node_modules/.bin/prisma \
    PRISMA_CLI_QUERY_ENGINE_TYPE=binary \
    PRISMA_SKIP_POSTINSTALL_GENERATE=1 \
    PRISMA_HIDE_UPDATE_MESSAGE=1 \
    PRISMA_ENGINES_CHECKSUM_IGNORE_MISSING=1 \
    PRISMA_OFFLINE_MODE=true \
    CHECKPOINT_DISABLE=1
WORKDIR /app
USER 65532:65532
EXPOSE 4000/tcp
ENTRYPOINT ["/app/.venv/bin/python", "/app/start.py"]
CMD ["--config", "/etc/litellm/config.yaml", "--port", "4000"]
