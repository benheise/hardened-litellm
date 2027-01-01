#!/usr/bin/env bash
# Test the OpenCode lab for Proxmox without a Proxmox server.
#
#   ci/test-proxmox.sh
#
# 1. Runs the real `lab` command, lab-broker and OpenTofu against a stand-in for Proxmox's
#    API (ci/proxmox/api.py), which notes each call.
# 2. Puts those calls, and a list of calls that must be refused, to Proxmox's
#    own permission code, with the roles of proxmox/install.sh. That code comes
#    from a Proxmox VE image, which runs without privileges and network.
#
# Needs root (it makes users and files like those in the VM, and deletes them), docker, tofu, jq, openssl, python3.
set -euo pipefail
cd "$(dirname "$0")/.."
image=dockurr/proxmox@sha256:cc20ad9c45a67eafe41da43cad5e9f2f91269b85cd28abba9697e408a80ed61e
fail() { echo "FAIL  $*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail "run this as root"
[[ ! -e /etc/opencode-lab ]] || fail "/etc/opencode-lab is there already; this test would overwrite it"
t=$(mktemp -d)
sock=/run/opencode-lab.sock code=/usr/local/lib/opencode-lab state=/var/lib/opencode-lab
for user in labctl opencode pipe; do ! id "$user" >/dev/null 2>&1 || fail "there is a user $user already"; done
! getent group lab >/dev/null || fail "there is a group lab already"
for path in "$sock" "$code" "$state"; do [[ ! -e "$path" ]] || fail "$path is there already"; done
clean() {
  kill "$api" "$listener" 2>/dev/null || true
  rm -rf "$t" /etc/opencode-lab "$sock" "$code" "$state"
  sed "/ pve\.test$/d" /etc/hosts >/tmp/hosts.$$ && cat /tmp/hosts.$$ >/etc/hosts; rm -f /tmp/hosts.$$
  for user in opencode pipe labctl; do userdel -r "$user" 2>/dev/null || true; done
  groupdel lab 2>/dev/null || true
}
api="" listener=""
trap clean EXIT

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$t/key" -out "$t/cert" -days 2 -subj /CN=pve.test -addext 'subjectAltName=DNS:pve.test' 2>/dev/null
mkdir "$t/shared"
python3 ci/proxmox/api.py "$t/shared/calls.log" "$t/cert" "$t/key" & api=$!
# The same users, files and rights as vm/setup.sh makes.
groupadd --system lab
useradd --system --user-group --no-create-home --home-dir "$state" labctl
for user in opencode pipe; do useradd --create-home -G lab "$user"; runuser -u "$user" -- mkdir "/home/$user/lab"; done
install -d -m 0755 /etc/opencode-lab "$code"
install -d -m 0700 -o labctl -g labctl "$state"
install -m 0644 proxmox/lab/main.tf proxmox/lab/.terraform.lock.hcl "$code/"
install -m 0755 proxmox/vm/lab-broker proxmox/vm/lab "$code/"
ssh-keygen -q -t ed25519 -N '' -C admin -f "$t/admin"
install -m 0644 "$t/admin.pub" /etc/opencode-lab/admin.pub
cat /etc/ssl/certs/ca-certificates.crt "$t/cert" >/etc/opencode-lab/ca.pem
install -m 0640 -g labctl /dev/null /etc/opencode-lab/token
printf 'opencode@pve!lab=11111111-2222-3333-4444-555555555555' >/etc/opencode-lab/token
printf '%s\n' LAB_NET=10.77.0 PVE_NAME=pve.test PVE_IP=127.0.0.1 PVE_NODE=pve PVE_POOL=opencode-lab PVE_STORAGE=local-lvm PVE_TEMPLATE=9000 PVE_FIRST_ID=5000 >/etc/opencode-lab/lab.env
echo off >/etc/opencode-lab/internet
echo "127.0.0.1 pve.test" >>/etc/hosts
(cd "$code" && tofu init -input=false -lockfile=readonly -no-color) # the real registry against the lock file
chmod -R a+rX "$code"
# In the VM, systemd does this: lab-broker.socket.
python3 - "$sock" "$code/lab-broker" <<'P' & listener=$!
import grp, os, socket, subprocess, sys
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); os.chown(sys.argv[1], 0, grp.getgrnam("lab").gr_gid); os.chmod(sys.argv[1], 0o660); s.listen()
running = []
while True:
    c, _ = s.accept()
    running = [p for p in running if p.poll() is None] + [subprocess.Popen(["runuser", "-u", "labctl", "--", "env", "NO_PROXY=pve.test", sys.argv[2]], stdin=c, stdout=subprocess.DEVNULL)]
    c.close()
P
for (( i = 0; i < 50; i++ )); do [[ ! -S "$sock" ]] || break; sleep 0.1; done
as() { runuser -u "$1" -- env HOME="/home/$1" "${@:2}"; }
lab() { as "${who:-opencode}" "$code/lab" "$@"; }
vms() { echo "$1" | as "${who:-opencode}" sh -c 'cat >~/lab/vms.auto.tfvars.json'; }
has() { grep -qE -- "$2" <<<"$1" || fail "expected '$2' in: $1"; }
refused() { local out; if out=$(lab "${@:2}" 2>&1); then fail "not refused: $*"; fi; has "$out" "$1"; }

lab check
vms '{"vms": {"web1": {"address": 10}, "db": {"address": 11, "memory": 4096, "disk": 30}}}'
has "$(lab plan)" "2 to add, 0 to change, 0 to destroy"
has "$(lab plan-json | jq -c '[.resource_changes[].change.actions[]]')" '\["create","create"\]'
lab apply >/dev/null
has "$(lab list)" '^5010 +web1 +running +10\.77\.0\.10 +opencode +0$'
has "$(lab plan)" "No changes"
lab apply >/dev/null
lab snapshot web1 clean; lab rollback web1 clean; lab delete-snapshot web1 clean; lab stop web1
has "$(lab plan)" "No changes" # stopped VMs stay stopped
lab start web1
vms '{"vms": {"db": {"address": 11, "memory": 2048, "disk": 30}}}'
has "$(lab plan)" "0 to add, 1 to change, 1 to destroy"
lab apply >/dev/null
refused "lab plan" apply
vms '{"vms": {"a": {"address": 12}, "b": {"address": 12}}}'
refused "used twice" plan
vms '{"vms": {"a": {"address": 12, "memory": 99999}}}'
refused "larger than" plan
vms '{"vms": {"a": {"address": 12, "user": "-oProxyCommand=touch x;"}}}'
refused "user name" plan
refused "usable user" ssh a true
vms '{"vms": {"a": {"address": 12, "keys": ["x"]}}}'
refused "unknown setting" plan
vms '{"vms": {"a": {"address": 12, "template": 5011}}}'
refused "not a template" plan
echo "ok    lab and OpenTofu make, change and delete VMs"

who=pipe
vms '{"vms": {"db": {"address": 150}}}'
refused "another user" plan
vms '{"vms": {"pipe-1": {"address": 11}}}'
refused "used twice" plan
refused "no lab VM" stop db
has "$(lab internet)" "^off$"
vms '{"vms": {"pipe-1": {"address": 150}}}'
has "$(lab plan)" "1 to add, 0 to change, 0 to destroy"
who=opencode
vms '{"vms": {"db": {"address": 11, "memory": 2048, "disk": 30}, "web2": {"address": 12}}}'
lab plan >/dev/null
who=pipe; lab apply >/dev/null
who=opencode; refused "another user changed" apply
has "$(lab plan)" "1 to add, 0 to change, 0 to destroy"
as opencode rm /home/opencode/.ssh/lab /home/opencode/.ssh/lab.pub # a new key must not replace the VMs there are
has "$(lab plan)" "1 to add, 0 to change, 0 to destroy"
lab apply >/dev/null
has "$(lab cleanup 7)" "no lab VMs that are 7 days old"
jq '.made.web2.time -= 800000' "$state/lists/opencode.json" >"$t/old"; cat "$t/old" >"$state/lists/opencode.json"
has "$(lab cleanup 7)" "1 to destroy"
lab apply >/dev/null
has "$(lab list)" '^5150 +pipe-1 +running +10\.77\.0\.150 +pipe '
vms '{"vms": {"broken": {"address": 13}, "web3": {"address": 14}}}' # in place of db
lab plan >/dev/null
refused "not everything was done" apply
has "$(jq -c '.vms | keys' "$state/lists/opencode.json")" '^\["web3"\]$'
[[ "$(lab list --json | jq length)" == 2 ]] || fail "not two VMs left"
for path in /etc/opencode-lab/token "$state/terraform.tfstate"; do ! as opencode cat "$path" >/dev/null 2>&1 || fail "opencode can read $path"; done
! as nobody "$code/lab" list >/dev/null 2>&1 || fail "a user outside the group lab got in"
has "$(as opencode python3 -c 'import socket; s=socket.socket(socket.AF_UNIX); s.connect("/run/opencode-lab.sock"); s.send(b"[1]"); s.shutdown(1); print(s.recv(999))')" "not a request"
echo "ok    each user has VMs of its own, and the token stays with labctl"

# shellcheck disable=SC1090
. <(grep '^ROLE_' proxmox/install.sh)
role() { echo "role:$1:$(tr ' ' , <<<"$2"):"; }
{
  printf '%s\n' 'user:root@pam:1:0::::::' 'user:opencode@pve:1:0::::::' 'token:opencode@pve!lab:0:1::' 'pool:opencode-lab::5010,5011,5012,5014,5150::'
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
