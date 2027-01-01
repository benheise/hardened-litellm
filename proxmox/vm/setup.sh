#!/usr/bin/env bash
# Set up OpenCode inside its VM. proxmox/install.sh runs this; by hand, to take
# over changes from this repository:
#
#   git clone https://github.com/benheise/hardened-litellm && cd hardened-litellm
#   sudo bash proxmox/vm/setup.sh              again, with the settings there are
#   sudo bash proxmox/vm/setup.sh --litellm http://192.168.1.2:4000
#                                              connect LiteLLM, or change its key
#   sudo bash proxmox/vm/setup.sh --http-at-home yes     (or no)
#                                              plain HTTP for devices at home
#
# Who can do what in this VM:
#   labadmin   you. Has sudo.
#   opencode   OpenCode and every command it runs. No sudo, no password. It can
#              read the LiteLLM key, because it uses it, but not the Proxmox token.
#   labctl     Holds the Proxmox token and OpenTofu's state. Does what users in
#              the group "lab" ask for with the command `lab`: see lab-broker.
set -euo pipefail
umask 022
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
conf=/etc/opencode-lab
die() { printf 'STOPPED: %s\n' "$*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }
[[ $EUID == 0 ]] || die "run this with sudo"

from="" litellm="" key="" http=""
while (( $# )); do
  case "$1" in
    --from) from=$2; shift 2 ;;
    --litellm) litellm=${2%/}; litellm=${litellm%/v1}; shift 2 ;;
    --http-at-home) http=$2; [[ "$http" == yes || "$http" == no ]] || die "--http-at-home yes, or no"; shift 2 ;;
    *) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
  esac
done
# shellcheck source=proxmox/versions.env
. "$here/../versions.env"

id opencode >/dev/null 2>&1 || useradd --create-home --shell /bin/bash opencode
passwd -q -l opencode
chmod 0700 /home/opencode
getent group lab >/dev/null || groupadd --system lab
id labctl >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /var/lib/opencode-lab --shell /usr/sbin/nologin labctl
usermod -aG lab opencode
install -d -m 0755 "$conf"
if [[ -n "$from" ]]; then
  for f in lab.env admin.pub ca.pem; do install -m 0644 "$from/$f" "$conf/$f"; done
  install -m 0640 -g labctl "$from/token" "$conf/token"
  key=$(cat "$from/litellm-key")
fi
[[ -s "$conf/lab.env" ]] || die "$conf/lab.env is missing. Start with proxmox/install.sh on the Proxmox server."
# shellcheck disable=SC1091
. "$conf/lab.env"
if [[ -n "$litellm" ]]; then
  [[ "$litellm" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "not an address: $litellm"
  LITELLM_URL=$litellm
  read -rsp "LiteLLM key for OpenCode, not shown: " key; echo
fi

usermod -aG lab "$ADMIN"
setting() { # NAME VALUE
  grep -v "^$1=" "$conf/lab.env" >"$conf/lab.env.new" || true
  printf '%s=%q\n' "$1" "$2" >>"$conf/lab.env.new"
  mv "$conf/lab.env.new" "$conf/lab.env"
}
if [[ -n "$http" ]]; then HTTP_AT_HOME=$http; setting HTTP_AT_HOME "$http"; fi

# OpenCode's settings are root's, and count for more than any that OpenCode can
# write. They are put together first, so that a wrong key changes nothing.
new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT
rules() { jq -s '.[0] + .[1]' "$1" "$here/rules.json" >"$new/opencode.json"; }
if [[ -n "$LITELLM_URL" && -n "$key" ]]; then
  command -v jq >/dev/null || { apt-get -qq -o DPkg::Lock::Timeout=300 update; apt-get -qq -y -o DPkg::Lock::Timeout=300 install curl jq >/dev/null; }
  XDG_CONFIG_HOME=$new/litellm bash "$repo/deploy/opencode/setup.sh" "$LITELLM_URL" <<<"$key" | grep -v '^Quit OpenCode'
  rules "$new/litellm/opencode/opencode.json"
  sed -i "s#$new/litellm#/etc#g" "$new/opencode.json"
  setting LITELLM_URL "$LITELLM_URL"
fi

say "Installing packages"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
apt-get -qq -o DPkg::Lock::Timeout=300 update
apt-get -qq -y -o DPkg::Lock::Timeout=300 upgrade >/dev/null
apt-get -qq -y -o DPkg::Lock::Timeout=300 install ca-certificates curl dnsmasq git jq nftables openssh-client qemu-guest-agent ripgrep unattended-upgrades >/dev/null
systemctl start qemu-guest-agent 2>/dev/null || true # needs the VM's agent device

say "Setting up the lab's network"
echo 'net.ipv4.ip_forward = 1' >/etc/sysctl.d/90-opencode-lab.conf
sysctl -q -p /etc/sysctl.d/90-opencode-lab.conf
cat >/etc/dnsmasq.d/opencode-lab.conf <<D
# Addresses and names for lab VMs. Asks public DNS servers, so that the lab does
# not learn the names in your home network.
listen-address=$LAB_NET.1
bind-dynamic
except-interface=lo
no-resolv
no-hosts
server=9.9.9.9
server=1.1.1.1
bogus-priv
stop-dns-rebind
dhcp-range=$LAB_NET.200,$LAB_NET.250,12h
D
# OpenCode could let itself in with a key of its own, and run outside its service's limits.
printf '# Written by proxmox/vm/setup.sh\nAllowUsers %s\n' "$ADMIN" >/etc/ssh/sshd_config.d/10-opencode-lab.conf
sshd -t || die "the SSH server does not take its settings"
systemctl try-reload-or-restart ssh
grep -q '^conf-dir=/etc/dnsmasq.d' /etc/dnsmasq.conf || echo 'conf-dir=/etc/dnsmasq.d/,*.conf' >>/etc/dnsmasq.conf
install -m 0755 "$here/lab-firewall" /usr/local/sbin/lab-firewall
lab-firewall
systemctl enable -q nftables dnsmasq
systemctl restart dnsmasq

say "Installing OpenTofu $TOFU_VERSION"
if [[ "$(readlink /usr/local/bin/tofu || true)" != "/opt/tofu/$TOFU_VERSION/tofu" ]]; then
  t=$(mktemp -d)
  curl -fsSL --retry 3 --speed-limit 10000 --speed-time 30 -o "$t/tofu.tgz" "https://github.com/opentofu/opentofu/releases/download/v$TOFU_VERSION/tofu_${TOFU_VERSION}_linux_amd64.tar.gz"
  echo "$TOFU_SHA256  $t/tofu.tgz" | sha256sum -c --quiet || die "OpenTofu is not the expected file"
  install -d "/opt/tofu/$TOFU_VERSION"
  tar -xzf "$t/tofu.tgz" -C "/opt/tofu/$TOFU_VERSION" --no-same-owner tofu
  ln -sfn "/opt/tofu/$TOFU_VERSION/tofu" /usr/local/bin/tofu
  rm -rf "$t"
fi

say "Installing the lab's service"
# All of this is root's, and labctl can only run it. So the limits in main.tf hold
# for everybody. The provider is checked against the hashes in the lock file.
code=/usr/local/lib/opencode-lab
t=$(mktemp -d)
install -m 0644 "$here/../lab/main.tf" "$here/../lab/.terraform.lock.hcl" "$t/"
install -m 0755 "$here/lab-broker" "$t/"
(cd "$t" && CHECKPOINT_DISABLE=1 tofu init -input=false -lockfile=readonly -no-color >"$t/init.log") || die "OpenTofu could not get its Proxmox provider: $(tail -n 20 "$t/init.log")"
rm "$t/init.log"
chmod -R a+rX "$t"
systemctl stop lab-broker.socket 2>/dev/null || true
for (( i = 0; ; i++ )); do # a change that is running finishes first
  systemctl list-units --no-legend 'lab-broker@*' | grep -q . || break
  (( i % 15 )) || echo "Waiting for a lab command to finish"
  (( i < 300 )) || { systemctl start lab-broker.socket; false; } || die "a lab command is still running: systemctl status 'lab-broker@*'"
  sleep 2
done
rm -rf "$code"
mv "$t" "$code"
install -m 0755 "$here/lab" /usr/local/bin/lab
install -m 0644 "$here/lab-broker.socket" "$here/lab-broker@.service" /etc/systemd/system/
grep -qF " $PVE_NAME" /etc/hosts || echo "$PVE_IP $PVE_NAME" >>/etc/hosts
systemctl daemon-reload
systemctl enable -q --now lab-broker.socket

say "Installing OpenCode"
install -m 0755 "$here/opencode-update.sh" /usr/local/sbin/opencode-update
install -m 0755 "$here/opencode-pair" /usr/local/sbin/opencode-pair
install -m 0755 "$here/opencode-health" /usr/local/sbin/opencode-health
install -m 0755 "$here/opencode-tailscale" /usr/local/sbin/opencode-tailscale
[[ -L /opt/opencode/current ]] || opencode-update --version "$OPENCODE_VERSION"
ln -sfn /opt/opencode/current/opencode /usr/local/bin/opencode

as() { runuser -u opencode -- env HOME=/home/opencode PATH=/usr/local/bin:/usr/bin:/bin "$@"; }
service=/home/opencode/.config/opencode/service.json
if ! as test -s "$service"; then
  as mkdir -p /home/opencode/.config/opencode
  jq -n --arg p "$(openssl rand -hex 24)" '{port: 4096, password: $p}' | as sh -c "umask 077; cat >$service"
fi
address=127.0.0.1
[[ "${HTTP_AT_HOME:-no}" != yes ]] || address=0.0.0.0
# shellcheck disable=SC2016
as sh -c 'umask 077; jq --arg a "$1" ".hostname = \$a" "$2" >"$2.new" && mv "$2.new" "$2"' _ "$address" "$service"

install -d -m 0755 /etc/opencode
if [[ ! -s "$new/opencode.json" ]]; then
  [[ -s /etc/opencode/opencode.json ]] || echo '{"enabled_providers": []}' >/etc/opencode/opencode.json # until there is LiteLLM: no other provider
  rules /etc/opencode/opencode.json
else install -m 0640 -g opencode "$new/litellm/opencode/litellm-key" /etc/opencode/litellm-key; fi
install -m 0644 "$new/opencode.json" /etc/opencode/opencode.json
sed "s/LAB_NET/$LAB_NET/g; s/TEMPLATE_ID/$PVE_TEMPLATE/g" "$here/lab.md" >/etc/opencode/lab.md
chmod 0644 /etc/opencode/lab.md

say "Preparing the lab folder"
as mkdir -p -m 0700 /home/opencode/.ssh
as test -f /home/opencode/.ssh/lab || as ssh-keygen -q -t ed25519 -N '' -C opencode-lab -f /home/opencode/.ssh/lab
# As OpenCode's user: root must not follow links that it may have put there.
as sh -c 'rm -f ~/.ssh/config && umask 077 && cat >~/.ssh/config' <<S
# Lab VMs come and go at the same addresses, so their host keys are not kept.
# They are on a network of their own, and no secret is sent to them.
Host $LAB_NET.*
  IdentityFile ~/.ssh/lab
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
  ConnectTimeout 10
  ServerAliveInterval 15
  ForwardAgent no
S
lab=/home/opencode/lab
if ! as test -d "$lab/.git"; then
  as mkdir -p "$lab"
  # shellcheck disable=SC2016
  for f in vms.auto.tfvars.json .gitignore; do as sh -c 'cat >"$1"' _ "$lab/$f" <"$here/../lab/$f"; done
  as git -C "$lab" init -q -b main
  as git -C "$lab" config user.name OpenCode
  as git -C "$lab" config user.email opencode@localhost
  as git -C "$lab" add -A
  as git -C "$lab" commit -q -m "Empty lab"
fi

install -m 0644 "$here/opencode.service" "$here/opencode-update.service" "$here/opencode-update.timer" "$here/opencode-health.service" "$here/opencode-health.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable -q opencode opencode-update.timer opencode-health.timer
systemctl start opencode-update.timer opencode-health.timer
systemctl restart opencode

say "Checking"
for (( i = 0; ; i++ )); do
  ! curl -s -o /dev/null -m 5 --noproxy '*' http://127.0.0.1:4096/ || break
  (( i < 30 )) || die "OpenCode does not answer. See: journalctl -u opencode"
  sleep 2
done
echo "OpenCode $(as opencode --version | grep -o '[0-9.]*$') answers"
as lab check

# The network settings and keys that cloud-init wrote stay. Without this, a
# change in Proxmox would make it start over and replace the VM's host keys.
touch /etc/cloud/cloud-init.disabled
if [[ -n "$from" ]]; then
  sed -i '/ opencode-install$/d' "/home/$ADMIN/.ssh/authorized_keys"
  rm -rf "$from"
fi
