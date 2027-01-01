#!/usr/bin/env bash
# Verify an image before it is deployed or built on.
#
#   scripts/verify-image.sh IMAGE:TAG | IMAGE@sha256:DIGEST
#
# IMAGE is one of
#   ghcr.io/benheise/hardened-litellm   this repository's images (the updater)
#   ghcr.io/benheise/hardened-open-webui
#   ghcr.io/benheise/hardened-egress
#   ghcr.io/benheise/hardened-tinfoil-proxy
#   ghcr.io/berriai/litellm             LiteLLM's own image, which the first is
#   docker.io/litellm/litellm           built from (CI)
#
# Checks that the multi-platform index
#   - has a keyless cosign signature made by the release workflow of that
#     image's project, recorded in Sigstore's transparency log;
#   - is not a build known to be malicious;
#   - contains linux/arm64 and linux/amd64 images, all built as the same
#     release, and as the release that the tag names: a tag that was moved to
#     another signed release is refused.
# LiteLLM signs this way from v1.111.0-dev.3 (and v1.108.15) on. Older releases
# used a key; the malicious v1.107.0 images carry a valid signature from it, so
# this script accepts no key.
#
# A signature proves who built an image, not that it is harmless: a release
# workflow that was broken into signs what it is told to. The waiting times in
# ci/plan.sh and litellm-update.sh are there for that case.
#
# Prints on success (stdout):  digest sha256:...
#                              version v...
#                              signed EPOCH     (when it was signed; for this
#                                               repository's images, scanned)
# Exit status: 0 verified, 1 refused, 2 usage or missing tool, 3 no such image.
#
#   COSIGN_TRUSTED_ROOT  a Sigstore trusted_root.json, for a host that cannot
#                        reach tuf-repo-cdn.sigstore.dev
#
# Needs: docker (buildx), cosign 3.x, jq.
set -euo pipefail

ISSUER=https://token.actions.githubusercontent.com
# LiteLLM v1.107.0 of 2026-10-21, docs.litellm.ai/blog/security-incident-oct-21-2026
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
own=0
case "$image" in
  ghcr.io/benheise/hardened-litellm | ghcr.io/benheise/hardened-open-webui | ghcr.io/benheise/hardened-egress | ghcr.io/benheise/hardened-tinfoil-proxy)
    workflow=build.yml own=1
    [[ "$image" != */hardened-open-webui ]] || workflow=webui.yml
    [[ "$image" != */hardened-egress ]] || workflow=egress.yml
    [[ "$image" != */hardened-tinfoil-proxy ]] || workflow=tinfoil.yml
    IDENTITY=https://github.com/benheise/hardened-litellm/.github/workflows/$workflow@refs/heads/main
    name=HARDENED_VERSION pattern='^v[0-9]+\.[0-9]+\.[0-9]+-h[0-9]+$' ;;
  ghcr.io/berriai/litellm | docker.io/litellm/litellm)
    IDENTITY=https://github.com/BerriAI/project-releaser/.github/workflows/release.yml@refs/heads/main
    name=LITELLM_RELEASE_TAG pattern='^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$' ;;
  *) refuse "no signer is known for $image" ;;
esac
for bad in $BAD_DIGESTS; do [[ "$digest" != "$bad" ]] || refuse "$digest is a known malicious build"; done

trust=(--certificate-identity "$IDENTITY" --certificate-oidc-issuer "$ISSUER")
[[ -z "${COSIGN_TRUSTED_ROOT:-}" ]] || trust+=(--trusted-root "$COSIGN_TRUSTED_ROOT")
err=$(mktemp)
trap 'rm -f "$err"' EXIT
sigs=$(cosign verify "${trust[@]}" --output json "$image@$digest" 2>"$err") || { cat "$err" >&2; refuse "no valid signature from $IDENTITY"; }
if (( own )); then
  # cosign's newer signature format doesn't show the time here. The build signs
  # a scan report for each platform, with the time of the scan.
  signed=""
  platforms=$(docker buildx imagetools inspect "$image@$digest" --raw | jq -r '.manifests[] | select(.platform.os == "linux") | .digest')
  [[ -n "$platforms" ]] || refuse "it is not a multi-platform image"
  for p in $platforms; do
    att=$(cosign verify-attestation "${trust[@]}" --type vuln "$image@$p" 2>"$err") || { cat "$err" >&2; refuse "no valid scan report for $p"; }
    t=$(jq -rs 'map(.payload | @base64d | fromjson | .predicate.metadata.scanFinishedOn | strings) | min // empty' <<<"$att")
    t=$(date -u -d "${t:-none}" +%s 2>/dev/null) || refuse "the scan report of $p has no time"
    [[ -n "$signed" ]] && (( signed <= t )) || signed=$t
  done
else
  # The first time it was signed. Signing the same digest again later doesn't
  # make it younger.
  signed=$(jq -r '[.[].optional.Bundle.Payload.integratedTime | numbers] | min // empty' <<<"$sigs")
fi
[[ "$signed" =~ ^[0-9]+$ ]] || refuse "its signature carries no time"

# The digest covers the image settings, so the signature vouches for them too.
images=$(docker buildx imagetools inspect "$image@$digest" --format '{{json .Image}}')
for arch in arm64 amd64; do
  jq -e --arg p "linux/$arch" 'has($p)' <<<"$images" >/dev/null || refuse "it has no linux/$arch image"
done
version=$(jq -r --arg n "$name=" '[to_entries[] | select(.key | startswith("linux/")) | [.value.config.Env[]? | select(startswith($n))][0] // "none"]
  | unique | join(",")' <<<"$images")
version=${version//$name=/}
[[ "$version" =~ $pattern ]] || refuse "its images don't name one release (${version:-none})"
[[ -z "$want_version" || "$want_version" == "$version" ]] || refuse "the tag says $want_version but the image was built as $version"

echo "digest $digest"
echo "version $version"
echo "signed $signed"
