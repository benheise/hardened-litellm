#!/usr/bin/env bash
# Scan an image from the local Docker daemon with Trivy and write its SBOM.
#
#   ci/scan.sh IMAGE OUTDIR
#
# Fails on a critical vulnerability that has a fix. Lower ones are listed: most
# sit in Python packages that upstream pins, so only upstream can move them, and
# failing here would hold back its fixes for everything else.
set -euo pipefail
image=${1:?usage: scan.sh IMAGE OUTDIR} out=${2:?usage: scan.sh IMAGE OUTDIR}
TRIVY_IMAGE=${TRIVY_IMAGE:-ghcr.io/aquasecurity/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36}
mkdir -p "$out"
out=$(cd "$out" && pwd)
trivy() {
  docker run --rm -v /var/run/docker.sock:/var/run/docker.sock:ro -v "$out:/out" -v trivy-cache:/root/.cache "$TRIVY_IMAGE" "$@"
}
trivy image -q --scanners vuln --timeout 15m --format json -o /out/trivy.json "$image"
trivy image -q --scanners vuln --timeout 15m --format cosign-vuln -o /out/trivy.cosign-vuln.json "$image"
trivy image -q --timeout 15m --format spdx-json -o /out/sbom.spdx.json "$image"
if [ "$(id -u)" != 0 ]; then sudo chown -R "$(id -u):$(id -g)" "$out"; fi
{
  echo "### Vulnerabilities ($(uname -m))"
  echo
  jq -r '[.Results[]?.Vulnerabilities[]?] | if length == 0 then "None known." else
    "| Severity | Package | Installed | Fixed in | ID |\n|---|---|---|---|---|",
    (sort_by(.Severity)[] | "| \(.Severity) | \(.PkgName) | \(.InstalledVersion) | \(.FixedVersion // "") | \(.VulnerabilityID) |") end' "$out/trivy.json"
} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
critical=$(jq '[.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL" and (.FixedVersion // "") != "")] | length' "$out/trivy.json")
[[ "$critical" == 0 ]] || { echo "scan.sh: $critical critical vulnerabilities have a fix" >&2; exit 1; }
