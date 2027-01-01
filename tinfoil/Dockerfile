# Tinfoil's local proxy (github.com/tinfoilsh/tinfoil-proxy), built from source
# into an image that holds two static programs, the root certificates and
# nothing else. Tinfoil's own image has a shell and a package manager.
#
# The source comes through Go's module proxy, and "go install" checks it and
# every package it uses against Go's public checksum log (sum.golang.org). So
# everyone gets the same code for a release. ci/plan-tinfoil.sh checks that it is
# the code that the release's tag on GitHub names.
#
# Build:  docker build -t hardened-tinfoil-proxy tinfoil
# .github/workflows/tinfoil.yml publishes it, built with the newest Go from
# Chainguard (BASE), whose signature it verifies first. Dependabot moves the
# image below, which is for builds by hand and for tests.
ARG BASE=docker.io/library/golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa
FROM ${BASE} AS build
USER 0
ARG RELEASE=v0.4.1
ENV RELEASE=${RELEASE} CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-trimpath GOMODCACHE=/mod GOBIN=/out GOSUMDB=sum.golang.org GOPROXY=https://proxy.golang.org
WORKDIR /src
COPY healthcheck/ ./
RUN ["go", "build", "-ldflags=-s -w -buildid=", "-o", "/out/healthcheck", "."]
RUN ["go", "generate", "-x", "."]

FROM scratch
ARG RELEASE=v0.4.1
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /out/ /
COPY --from=build /mod/github.com/tinfoilsh/tinfoil-proxy@${RELEASE}/LICENSE /LICENSE
ARG HARDENED_VERSION=dev
LABEL org.opencontainers.image.source=https://github.com/benheise/hardened-litellm \
      org.opencontainers.image.title=hardened-tinfoil-proxy \
      org.opencontainers.image.version=${HARDENED_VERSION}
ENV HARDENED_VERSION=${HARDENED_VERSION}
USER 65532:65532
EXPOSE 3301/tcp
ENTRYPOINT ["/tinfoil-proxy"]
CMD ["--bind", "0.0.0.0", "--allowed-host", "tinfoil"]
