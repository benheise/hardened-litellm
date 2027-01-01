#!/usr/bin/env bash
# Test the OpenCode lab for Proxmox without a Proxmox server.
#
#   ci/test-proxmox.sh
#
# 1. Runs the real `lab` command and OpenTofu against a stand-in for Proxmox's
#    API (ci/proxmox/api.py), which notes each call.
# 2. Puts those calls, and a list of calls that must be refused, to Proxmox's
#    own permission code, with the roles of proxmox/install.sh. That code comes
#    from a Proxmox VE image, which runs without privileges and network.
#
# Needs root (for /etc/opencode-lab), docker, tofu, jq, openssl, python3.
set -euo pipefail
cd "$(dirname "$0")/.."
image=dockurr/proxmox@sha256:cc20ad9c45a67eafe41da43cad5e9f2f91269b85cd28abba9697e408a80ed61e
fail() { echo "FAIL  $*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail "run this as root"
[[ ! -e /etc/opencode-lab ]] || fail "/etc/opencode-lab is there already; this test would overwrite it"
t=$(mktemp -d)
trap 'kill $api 2>/dev/null || true; rm -rf "$t" /etc/opencode-lab; sed -i "/ pve\.test$/d" /etc/hosts 2>/dev/null || true' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$t/key" -out "$t/cert" -days 2 -subj /CN=pve.test -addext 'subjectAltName=DNS:pve.test' 2>/dev/null
mkdir "$t/shared"
python3 ci/proxmox/api.py "$t/shared/calls.log" "$t/cert" "$t/key" & api=$!
mkdir -p /etc/opencode-lab "$t/home/.ssh"
cp -r proxmox/lab "$t/home/lab"
ssh-keygen -q -t ed25519 -N '' -f "$t/home/.ssh/lab"
cp "$t/home/.ssh/lab.pub" /etc/opencode-lab/admin.pub
cat /etc/ssl/certs/ca-certificates.crt "$t/cert" >/etc/opencode-lab/ca.pem
printf 'opencode@pve!lab=11111111-2222-3333-4444-555555555555' >/etc/opencode-lab/token
printf '%s\n' LAB_NET=10.77.0 PVE_NAME=pve.test PVE_IP=127.0.0.1 PVE_NODE=pve PVE_POOL=opencode-lab PVE_STORAGE=local-lvm PVE_TEMPLATE=9000 PVE_FIRST_ID=5000 >/etc/opencode-lab/lab.env
echo "127.0.0.1 pve.test" >>/etc/hosts
lab() { HOME=$t/home NO_PROXY=pve.test,127.0.0.1 no_proxy=pve.test,127.0.0.1 bash proxmox/vm/lab "$@"; }
vms() { echo "$1" >"$t/home/lab/vms.auto.tfvars.json"; }
has() { grep -qF -- "$2" <<<"$1" || fail "expected '$2' in: $1"; }

lab init # the real registry against the lock file
lab check
vms '{"vms": {"web1": {"address": 10}, "db": {"address": 11, "memory": 4096, "disk": 30}}}'
has "$(lab plan)" "2 to add, 0 to change, 0 to destroy"
lab apply >/dev/null
has "$(lab list)" $'5010\tweb1\trunning\t10.77.0.10'
has "$(lab plan)" "No changes"
lab apply >/dev/null
lab snapshot web1 clean; lab rollback web1 clean; lab delete-snapshot web1 clean; lab stop web1; lab start web1
vms '{"vms": {"db": {"address": 11, "memory": 2048, "disk": 30}}}'
has "$(lab plan)" "0 to add, 1 to change, 1 to destroy"
lab apply >/dev/null
! lab apply 2>/dev/null || fail "a plan was used twice"
vms '{"vms": {"a": {"address": 12}, "b": {"address": 12}}}'
! lab plan >/dev/null 2>&1 || fail "two VMs got the same address"
vms '{"vms": {"a": {"address": 12, "user": "-oProxyCommand=touch x;"}}}'
! lab ssh a true 2>/dev/null || fail "a user name became an ssh option"
echo "ok    lab and OpenTofu make, change and delete VMs"

# shellcheck disable=SC1090
. <(grep '^ROLE_' proxmox/install.sh)
role() { echo "role:$1:$(tr ' ' , <<<"$2"):"; }
{
  printf '%s\n' 'user:root@pam:1:0::::::' 'user:opencode@pve:1:0::::::' 'token:opencode@pve!lab:0:1::' 'pool:opencode-lab::5010,5011::'
  role OpenCodeLab "$ROLE_LAB"; role OpenCodeStorage "$ROLE_STORAGE"; role OpenCodeTemplate "$ROLE_TEMPLATE"; role OpenCodeNet "$ROLE_NET"
  for who in 'opencode@pve' 'opencode@pve!lab'; do
    printf '%s\n' "acl:1:/pool/opencode-lab:$who:OpenCodeLab:" "acl:0:/storage/local-lvm:$who:OpenCodeStorage:" "acl:0:/vms/9000:$who:OpenCodeTemplate:" "acl:0:/sdn/zones/oclab/lab0:$who:OpenCodeNet:"
  done
} >"$t/shared/user.cfg"
cp ci/proxmox/permissions.pl "$t/shared/"
chmod -R a+rX "$t" "$t/shared"
out=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges -v "$t/shared:/t:ro" --entrypoint perl "$image" /t/permissions.pl 2>&1) || fail "$out"
echo "$out"
[[ "$(tail -n 1 <<<"$out")" == "ALL AS EXPECTED" ]] || fail "permissions"
