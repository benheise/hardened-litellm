#!/usr/bin/env bash
# Decide what the egress workflow builds. Prints KEY=VALUE lines:
#
#   version=vX.Y.Z-hN           the name of this build: egress/VERSION, and
#                               N = BUILD_NUMBER
#   base=cgr.dev/...@sha256:... Chainguard's newest Go, verified
#   build=true|false            false when a scheduled run has nothing to do
#
# The program uses only Go's standard library, so a newer Go is all that a
# rebuild brings. A scheduled run (EVENT=schedule) builds when the last build
# is 6 days old.
#
# Needs a checkout with tags, git, docker (buildx), cosign 3.x, jq.
set -euo pipefail
cd "$(dirname "$0")/.."
now=$(date -u +%s)

release=$(cat egress/VERSION)
[[ "$release" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "egress/VERSION must hold vX.Y.Z" >&2; exit 1; }
last=$(git tag --list 'egress-v*-h*' | sort -V | tail -1)
last_release=${last#egress-} last_release=${last_release%-h*}
[[ "$(printf '%s\n' "${last_release:-$release}" "$release" | sort -V | tail -1)" == "$release" ]] \
  || { echo "egress/VERSION is $release, older than the last build's $last_release; the Pi would never install it" >&2; exit 1; }

base=${BASE_IMAGE:-cgr.dev/chainguard/go}
digest=$(docker buildx imagetools inspect "$base:latest" --format '{{json .Manifest}}' | jq -r .digest)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "cannot resolve $base:latest" >&2; exit 1; }
trust=()
[[ -z "${COSIGN_TRUSTED_ROOT:-}" ]] || trust=(--trusted-root "$COSIGN_TRUSTED_ROOT")
cosign verify "${trust[@]}" --certificate-identity https://github.com/chainguard-images/images/.github/workflows/release.yaml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com "$base@$digest" >/dev/null || { echo "verification FAILED for $base@$digest; not building anything" >&2; exit 1; }

build=true
if [[ "${EVENT:-}" == schedule && -n "$last" ]]; then
  built=$(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$last")
  (( now - built >= 6 * 86400 )) || build=false
fi
printf 'version=%s-h%s\nbase=%s@%s\nbuild=%s\n' "$release" "${BUILD_NUMBER:-0}" "$base" "$digest" "$build"
