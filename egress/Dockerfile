# The outbound allowlist proxy (main.go): one static program and nothing else.
# Only Go's standard library, so there are no other packages to keep current.
#
# Build:  docker build -t hardened-egress egress
# .github/workflows/egress.yml publishes it, built with the newest Go from
# Chainguard (BASE), whose signature it verifies first. Dependabot moves the
# image below, which is for builds by hand and for tests.
ARG BASE=docker.io/library/golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa
FROM ${BASE} AS build
USER 0
WORKDIR /src
COPY go.mod *.go ./
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-trimpath
RUN ["go", "vet", "./..."]
RUN ["go", "test", "-count=1", "./..."]
RUN ["go", "build", "-ldflags=-s -w -buildid=", "-o", "/out/egress", "."]

FROM scratch
COPY --from=build /out/ /
ARG HARDENED_VERSION=dev
LABEL org.opencontainers.image.source=https://github.com/benheise/hardened-litellm \
      org.opencontainers.image.title=hardened-egress \
      org.opencontainers.image.version=${HARDENED_VERSION} \
      org.opencontainers.image.licenses=MIT
ENV HARDENED_VERSION=${HARDENED_VERSION}
USER 65532:65532
EXPOSE 3128/tcp 4000/tcp
ENTRYPOINT ["/egress"]
