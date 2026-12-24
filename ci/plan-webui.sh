#!/usr/bin/env bash
# Decide what the webui workflow builds. Prints KEY=VALUE lines:
#
#   commit=...                  the commit of Open WebUI's release
#   release=vX.Y.Z              its version
#   version=vX.Y.Z-hN           the name of this build (N = BUILD_NUMBER)
#   base=cgr.dev/...@sha256:... the newest Wolfi base image, verified
#   build=true|false            false when a scheduled run has nothing to do
#
# Open WebUI signs neither its images nor its tags. What stands in for that:
# the build takes a commit of its GitHub repository and nothing else; the
# release must have been public for UPSTREAM_MIN_AGE_HOURS, to leave time for a
# bad one to be noticed; and a release that was built here before must still
# name the same commit.
#
# A scheduled run (EVENT=schedule) builds only for a newer release, or when the
# last build is 6 days old, to take newer Wolfi packages.
#
# Needs a checkout with tags, git, curl, docker (buildx), cosign 3.x, jq.
# GH_TOKEN, if set, is used to read the release list.
set -euo pipefail
cd "$(dirname "$0")/.."
UPSTREAM_MIN_AGE_HOURS=${UPSTREAM_MIN_AGE_HOURS:-72}
[[ "$UPSTREAM_MIN_AGE_HOURS" =~ ^[0-9]+$ ]] || { echo "UPSTREAM_MIN_AGE_HOURS must be a whole number" >&2; exit 2; }
now=$(date -u +%s)

last=$(git tag --list 'webui-v*-h*' | sort -V | tail -1)
last_release=${last#webui-} last_release=${last_release%-h*}
# Never older than what the last build used.
floor=${last_release:-v0.14.3}

auth=()
[[ -z "${GH_TOKEN:-}" ]] || auth=(-H "Authorization: Bearer $GH_TOKEN")
releases=$(curl -fsS --retry 3 "${auth[@]}" 'https://api.github.com/repos/open-webui/open-webui/releases?per_page=50')
release=""
while read -r v published; do
  age=$(( (now - $(date -u -d "$published" +%s)) / 3600 ))
  if (( age < UPSTREAM_MIN_AGE_HOURS )); then echo "$v is only $age h old" >&2; continue; fi
  release=$v
  break
done < <(jq -r '.[] | select((.draft or .prerelease) | not) | select(.tag_name | test("^v[0-9]+\\.[0-9]+\\.[0-9]+$")) | "\(.tag_name) \(.published_at)"' <<<"$releases" \
  | sort -rV | awk -v f="$floor" '{ print } $1 == f { exit }')
[[ -n "$release" ]] || { echo "no Open WebUI release from $floor on is due" >&2; exit 1; }
[[ "$(printf '%s\n' "$floor" "$release" | sort -V | tail -1)" == "$release" ]] || { echo "$release is older than $floor" >&2; exit 1; }

# An annotated tag has a second line, ending in ^{}, with the commit.
refs=$(git ls-remote https://github.com/open-webui/open-webui "refs/tags/$release" "refs/tags/$release^{}")
commit=$(tail -1 <<<"$refs" | cut -f1)
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo "cannot find the commit of $release" >&2; exit 1; }
if [[ "$release" == "$last_release" ]]; then
  before=$(git for-each-ref --format='%(contents)' "refs/tags/$last" | sed -n 's/^source //p')
  [[ "$before" == "$commit" ]] || { echo "the tag $release was MOVED: $last was built from ${before:-an unknown commit}, now it names $commit. Not building anything" >&2; exit 1; }
fi

base=${BASE_IMAGE:-cgr.dev/chainguard/wolfi-base}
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
printf 'commit=%s\nrelease=%s\nversion=%s-h%s\nbase=%s@%s\nbuild=%s\n' "$commit" "$release" "$release" "${BUILD_NUMBER:-0}" "$base" "$digest" "$build"
