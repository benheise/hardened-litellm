#!/usr/bin/env bash
# Decide what the build workflow builds. Prints KEY=VALUE lines:
#
#   upstream=IMAGE@sha256:...   LiteLLM's image to build from, verified
#   release=vX.Y.Z              its version
#   version=vX.Y.Z-hN           the name of this build (N = BUILD_NUMBER)
#   build=true|false            false when a scheduled run has nothing to do
#
# The LiteLLM release is the newest stable one that passes
# scripts/verify-image.sh and was signed at least UPSTREAM_MIN_AGE_HOURS ago.
# That wait is what protects against a poisoned release that is validly
# signed, as v1.107.0 was. One still too young is passed over for the one before.
#
# A scheduled run (EVENT=schedule) builds only for a newer LiteLLM release, or
# when the last build is 6 days old, to take newer Wolfi packages.
#
# Needs a checkout with tags, git, docker (buildx), cosign 3.x, jq.
set -euo pipefail
cd "$(dirname "$0")/.."
UPSTREAM_IMAGE=${UPSTREAM_IMAGE:-ghcr.io/berriai/litellm}
UPSTREAM_MIN_AGE_HOURS=${UPSTREAM_MIN_AGE_HOURS:-72}
[[ "$UPSTREAM_MIN_AGE_HOURS" =~ ^[0-9]+$ ]] || { echo "UPSTREAM_MIN_AGE_HOURS must be a whole number" >&2; exit 2; }
now=$(date -u +%s)

last=$(git tag --list 'v*-h*' | sort -V | tail -1)
last_release=${last%-h*}
# Never older than what the last build used.
floor=${last_release:-v1.114.0}

tags=$(git ls-remote --tags --refs https://github.com/BerriAI/litellm 'v*')
mapfile -t candidates < <(sed -n 's|.*refs/tags/\(v[0-9]*\.[0-9]*\.[0-9]*\)$|\1|p' <<<"$tags" | sort -urV \
  | awk -v f="$floor" '{ print } $0 == f { exit }' | head -25)
upstream="" release=""
for v in "${candidates[@]}"; do
  rc=0
  got=$(scripts/verify-image.sh "$UPSTREAM_IMAGE:$v") || rc=$?
  if (( rc == 3 )); then echo "$v has no image (yet)" >&2; continue; fi
  (( rc == 0 )) || { echo "verification FAILED for $UPSTREAM_IMAGE:$v; not building anything" >&2; exit 1; }
  signed=$(sed -n 's/^signed //p' <<<"$got")
  if (( now - signed < UPSTREAM_MIN_AGE_HOURS * 3600 )); then
    echo "$v is verified, but only $(( (now - signed) / 3600 )) h old" >&2
    continue
  fi
  upstream=$UPSTREAM_IMAGE@$(sed -n 's/^digest //p' <<<"$got") release=$v
  break
done
[[ -n "$upstream" ]] || { echo "no LiteLLM release from $floor on is due" >&2; exit 1; }

build=true
if [[ "${EVENT:-}" == schedule && -n "$last" && "$release" == "$last_release" ]]; then
  built=$(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$last")
  (( now - built >= 6 * 86400 )) || build=false
fi
printf 'upstream=%s\nrelease=%s\nversion=%s-h%s\nbuild=%s\n' "$upstream" "$release" "$release" "${BUILD_NUMBER:-0}" "$build"
