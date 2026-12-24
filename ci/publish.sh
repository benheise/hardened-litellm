#!/usr/bin/env bash
# Join the two tested platform images, sign them, and give them their tag.
#
#   ci/publish.sh IMAGE VERSION SCANS
#
# SCANS holds scan-amd64/ and scan-arm64/, each with the digest that was pushed
# its SBOM and its scan. The tag comes after the signature, and the git tag that the
# updater looks for comes after this script, so the updater never finds a
# release that is not signed yet.
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?} version=${2:?} scans=${3:?}
amd=$(cat "$scans/scan-amd64/digest") arm=$(cat "$scans/scan-arm64/digest")
staging=$image:staging-$version
docker buildx imagetools create -t "$staging" "$image@$amd" "$image@$arm"
digest=$(docker buildx imagetools inspect "$staging" --format '{{json .Manifest}}' | jq -r .digest)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "could not resolve $staging" >&2; exit 1; }

cosign sign --yes --recursive "$image@$digest"
for arch in amd64 arm64; do
  platform=$image@$(cat "$scans/scan-$arch/digest")
  cosign attest --yes --type spdxjson --predicate "$scans/scan-$arch/sbom.spdx.json" "$platform"
  # verify-image.sh takes the age of a build from the scan time in this one.
  cosign attest --yes --type vuln --predicate "$scans/scan-$arch/trivy.cosign-vuln.json" "$platform"
done
docker buildx imagetools create -t "$image:$version" "$image@$digest"
for i in 1 2 3; do
  got=$(scripts/verify-image.sh "$image:$version") && break
  (( i < 3 )) || exit 1
  sleep 10
done
echo "$got"
grep -qx "digest $digest" <<<"$got"
