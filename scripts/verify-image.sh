#!/usr/bin/env bash
# Verify a published LiteLLM image before deploying it.
#
#   scripts/verify-image.sh IMAGE:vX.Y.Z | IMAGE@sha256:DIGEST
#
# Checks that the multi-platform index
#   - has a keyless cosign signature made by LiteLLM's release workflow
#     (BerriAI/project-releaser, release.yml, on main), recorded in Sigstore's
#     transparency log;
#   - is not a build known to be malicious;
#   - contains linux/arm64 and linux/amd64 images, all built as the same
#     release, and as the release that the tag names: a tag that was moved to
#     another signed release is refused.
# LiteLLM signs this way from v1.111.0-dev.3 (and v1.108.15) on. Older releases
# used a key; the malicious v1.107.0 images carry a valid signature from it, so
# this script accepts no key.
#
# A signature proves who built an image, not that it is harmless: a release
# workflow that was broken into signs what it is told to. The waiting time in
# litellm-update.sh is there for that case.
#
# Prints on success (stdout):  digest sha256:...
#                              version vX.Y.Z
#                              signed EPOCH     (from the transparency log)
# Exit status: 0 verified, 1 refused, 2 usage or missing tool, 3 no such image.
#
#   COSIGN_TRUSTED_ROOT  a Sigstore trusted_root.json, for a host that cannot
#                        reach tuf-repo-cdn.sigstore.dev
#
# Needs: docker (buildx), cosign 3.x, jq.
set -euo pipefail

IDENTITY=https://github.com/BerriAI/project-releaser/.github/workflows/release.yml@refs/heads/main
ISSUER=https://token.actions.githubusercontent.com
# v1.107.0 of 2026-10-21, docs.litellm.ai/blog/security-incident-oct-21-2026
BAD_DIGESTS="sha256:1bbcb1443bc962e45f5aad53fe3d2c30600e0379715fb6c664cdd3ac126c339e"

ref=${1:?usage: verify-image.sh IMAGE:TAG or IMAGE@sha256:DIGEST}
for tool in docker cosign jq; do
  command -v "$tool" >/dev/null || { echo "verify-image.sh: $tool is required" >&2; exit 2; }
done
refuse() { echo "verify-image.sh: REFUSED $ref: $*" >&2; exit 1; }

want_version=""
case "$ref" in
  *@sha256:*) image=${ref%@*} digest=${ref#*@} ;;
  *)
    image=${ref%:*} want_version=${ref##*:}
    if ! out=$(docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' 2>&1); then
      echo "$out" >&2
      if grep -qiE 'not found|manifest unknown' <<<"$out"; then exit 3; fi
      exit 1
    fi
    digest=$(jq -r '.digest' <<<"$out")
    ;;
esac
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || refuse "could not resolve it to a digest"
for bad in $BAD_DIGESTS; do [[ "$digest" != "$bad" ]] || refuse "$digest is a known malicious build"; done

trust=(--certificate-identity "$IDENTITY" --certificate-oidc-issuer "$ISSUER")
[[ -z "${COSIGN_TRUSTED_ROOT:-}" ]] || trust+=(--trusted-root "$COSIGN_TRUSTED_ROOT")
err=$(mktemp)
trap 'rm -f "$err"' EXIT
sigs=$(cosign verify "${trust[@]}" --output json "$image@$digest" 2>"$err") || { cat "$err" >&2; refuse "no valid signature from $IDENTITY"; }
# The first time it was signed. Signing the same digest again later doesn't
# make it younger.
signed=$(jq -r '[.[].optional.Bundle.Payload.integratedTime | numbers] | min // empty' <<<"$sigs")
[[ "$signed" =~ ^[0-9]+$ ]] || refuse "the signature carries no transparency-log time"

# The digest covers the image settings, so the signature vouches for them too.
images=$(docker buildx imagetools inspect "$image@$digest" --format '{{json .Image}}')
for arch in arm64 amd64; do
  jq -e --arg p "linux/$arch" 'has($p)' <<<"$images" >/dev/null || refuse "it has no linux/$arch image"
done
version=$(jq -r '[to_entries[] | select(.key | startswith("linux/")) | [.value.config.Env[]? | select(startswith("LITELLM_RELEASE_TAG="))][0] // "none"]
  | unique | join(",")' <<<"$images")
version=${version//LITELLM_RELEASE_TAG=/}
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || refuse "its images don't name one release (${version:-none})"
[[ -z "$want_version" || "$want_version" == "$version" ]] || refuse "the tag says $want_version but the image was built as $version"

echo "digest $digest"
echo "version $version"
echo "signed $signed"
