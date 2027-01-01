#!/usr/bin/env bash
# Decide what the tinfoil workflow builds. Prints KEY=VALUE lines:
#
#   release=vX.Y.Z              Tinfoil's release of its proxy
#   version=vX.Y.Z-hN           the name of this build (N = BUILD_NUMBER)
#   base=cgr.dev/...@sha256:... Chainguard's newest Go, verified
#   build=true|false            false when a scheduled run has nothing to do
#
# The release is the newest stable one that has been public for
# UPSTREAM_MIN_AGE_HOURS, to leave time for a bad one to be noticed. What is
# built from it is checked against Go's checksum log (tinfoil/Dockerfile).
#
# A scheduled run (EVENT=schedule) builds only for a newer release, or when the
# last build is 6 days old, to take a newer Go.
#
# Needs a checkout with tags, git, curl, docker (buildx), cosign 3.x, jq.
# GH_TOKEN, if set, is used to read the release list.
set -euo pipefail
cd "$(dirname "$0")/.."
UPSTREAM_MIN_AGE_HOURS=${UPSTREAM_MIN_AGE_HOURS:-72}
[[ "$UPSTREAM_MIN_AGE_HOURS" =~ ^[0-9]+$ ]] || { echo "UPSTREAM_MIN_AGE_HOURS must be a whole number" >&2; exit 2; }
now=$(date -u +%s)

last=$(git tag --list 'tinfoil-v*-h*' | sort -V | tail -1)
last_release=${last#tinfoil-} last_release=${last_release%-h*}
# Never older than what the last build used.
floor=${last_release:-v0.4.1}

auth=()
[[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
releases=$(curl -fsS --retry 3 "${auth[@]}" 'https://api.github.com/repos/tinfoilsh/tinfoil-proxy/releases?per_page=50')
release=""
while read -r v published; do
  age=$(( (now - $(date -u -d "$published" +%s)) / 3600 ))
  if (( age < UPSTREAM_MIN_AGE_HOURS )); then echo "$v is only $age h old" >&2; continue; fi
  release=$v
  break
done < <(jq -r '.[] | select((.draft or .prerelease) | not) | select(.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.tag_name) \(.published_at)"' <<<"$releases" \
  | sort -rV | awk -v f="$floor" '{ print } $1 == f { exit }')
[[ -n "$release" ]] || { echo "no Tinfoil proxy release from $floor on is due" >&2; exit 1; }
[[ "$(printf '%s\n' "$floor" "$release" | sort -V | tail -1)" == "$release" ]] || { echo "$release is older than $floor" >&2; exit 1; }

# Go's module proxy keeps the code that it saw first. If the tag was moved
# since, what is built would not be what people see on GitHub.
refs=$(git ls-remote https://github.com/tinfoilsh/tinfoil-proxy "refs/tags/$release" "refs/tags/$release^{}")
commit=$(tail -1 <<<"$refs" | cut -f1) # an annotated tag has a second line, with the commit
built_from=$(curl -fsS --retry 3 "https://proxy.golang.org/github.com/tinfoilsh/tinfoil-proxy/@v/$release.info" | jq -r '.Origin.Hash // empty')
[[ "$commit" =~ ^[0-9a-f]{40}$ && "$commit" == "$built_from" ]] \
  || { echo "the tag $release names ${commit:-no commit}, but Go's module proxy has ${built_from:-an unknown commit}. Not building anything" >&2; exit 1; }

base=${BASE_IMAGE:-cgr.dev/chainguard/go}
digest=$(docker buildx imagetools inspect "$base:latest" --format '{{json .Manifest}}' | jq -r .digest)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "cannot resolve $base:latest" >&2; exit 1; }
trust=()
[[ -z "${COSIGN_TRUSTED_ROOT:-}" ]] || trust=(--trusted-root "$COSIGN_TRUSTED_ROOT")
cosign verify "${trust[@]}" --certificate-identity https://github.com/chainguard-images/images/.github/workflows/release.yaml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com "$base@$digest" >/dev/null || { echo "verification FAILED for $base@$digest; not building anything" >&2; exit 1; }

build=true
if [[ "${EVENT:-}" == schedule && "$release" == "$last_release" ]]; then
  built=$(git for-each-ref --format='%(creatordate:unix)' "refs/tags/$last")
  (( now - built >= 6 * 86400 )) || build=false
fi
printf 'release=%s\nversion=%s-h%s\nbase=%s@%s\nbuild=%s\n' "$release" "$release" "${BUILD_NUMBER:-0}" "$base" "$digest" "$build"
