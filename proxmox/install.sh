#!/usr/bin/env bash
# Set up an OpenCode VM on a Proxmox VE server, and a closed-off lab in which
# OpenCode can create and manage VMs. Run as root on the Proxmox server:
#
#   bash proxmox/install.sh                        set everything up; asks first
#   bash proxmox/install.sh --dry-run              show what it would do
#   bash proxmox/install.sh --allow-template 9001  let OpenCode clone one more
#                                                  template of yours
#   bash proxmox/install.sh --allow-litellm http://192.168.1.2:4000
#                                                  let the VM reach LiteLLM, when
#                                                  that is added or moved later
#   bash proxmox/install.sh --remove               undo; asks first
#
# Settings, asked for when they are left out:
#   --ip 192.168.1.50/24       a free, fixed address for the OpenCode VM
#   --gateway 192.168.1.1      your router (default: this server's own)
#   --ssh-key FILE             your public key, for logging in to the VM
#   --litellm URL              LiteLLM, such as http://192.168.1.2:4000
#   --http-at-home             also open OpenCode over plain HTTP at home. Without
#                              this, it opens over HTTPS with Tailscale, which you
#                              set up in the VM afterwards, or an SSH tunnel
#   --allow-from CIDR          who may log in to the VM with SSH, and use plain HTTP
#                              (default: the VM's network)
#   --storage NAME             for VM disks (default: local-zfs or local-lvm)
#   --bridge NAME, --vlan N    the home network (default: vmbr0, and this server's VLAN)
#   --dns ADDRESS              DNS server for the VM (default: this server's)
#   --vmid N, --template-id N  default 900 and 9000
#   --yes                      don't ask for confirmation (not for --remove)
#
# What it makes:
#   - the pool "opencode-lab", and a network "lab0" that is connected to nothing
#     but the OpenCode VM, which is its only way out;
#   - a template VM for lab VMs, outside the pool;
#   - the user opencode@pve with a token that can create and change VMs in that
#     pool, on that storage, by cloning that template, and do nothing else. It
#     can't choose a VM's network: see ROLE_LAB below;
#   - the OpenCode VM itself, outside the pool, so that OpenCode can't change it;
#   - firewall rules on this server, which keep lab VMs away from it, and keep the
#     OpenCode VM away from your home network, except for LiteLLM and this server's
#     API. They apply to these VMs only.
#
# Existing VMs, containers and networks are not touched. Needs Proxmox VE 9.
set -euo pipefail
umask 077
here=$PWD self=$(realpath "$0")
cd "$(dirname "$self")"
# shellcheck source=proxmox/versions.env
. ./versions.env

POOL=opencode-lab ZONE=oclab VNET=lab0
PVE_USER=opencode@pve TOKEN=lab
LAB_NET=10.77.0 # .1 is the OpenCode VM
FIRST_ID=5000   # lab VM 10.77.0.N gets number 5000 + N
ADMIN=labadmin
GUARD=opencode-lab-guard.service GUARD_RULES=opencode-lab-guard.nft
# No VM.Config.Network, on purpose. With it, a VM could be given a network card
# without a bridge. Proxmox runs those through the server's own network stack,
# past lab0, to the home network and the server itself. A clone keeps the card
# of its template, which is on lab0. No VM.Console, VM.GuestAgent, VM.Backup or
# VM.Migrate either: nothing here needs them.
ROLE_LAB="Pool.Audit VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Options VM.PowerMgmt VM.Snapshot VM.Snapshot.Rollback"
ROLE_STORAGE="Datastore.AllocateSpace Datastore.Audit"
ROLE_TEMPLATE="VM.Audit VM.Clone"
ROLE_NET="SDN.Use"

die() { printf 'STOPPED: %s\n' "$*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

action=install ip="" gateway="" keyfile="" litellm="" allow="" storage="" bridge=vmbr0 vlan="" dns="" vmid=900 tmpl=9000 yes=0 extra="" http=no
while (( $# )); do
  case "$1" in
    --dry-run | --remove) action=${1#--}; shift; continue ;;
    --yes) yes=1; shift; continue ;;
    --http-at-home) http=yes; shift; continue ;;
    -h | --help) sed -n '2,/^set -euo/p' "$self" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  esac
  (( $# >= 2 )) || die "$1 needs a value, or is unknown (see --help)"
  case "$1" in
    --allow-template) action=allow-template extra=$2 ;;
    --allow-litellm) action=allow-litellm litellm=${2%/} ;;
    --ip) ip=$2 ;;
    --gateway) gateway=$2 ;;
    --ssh-key) keyfile=$2; [[ "$2" == /* ]] || keyfile=$here/$2 ;;
    --litellm) litellm=${2%/} ;;
    --allow-from) allow=$2 ;;
    --storage) storage=$2 ;;
    --bridge) bridge=$2 ;;
    --vlan) vlan=$2 ;;
    --dns) dns=$2 ;;
    --vmid) vmid=$2 ;;
    --template-id) tmpl=$2 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
  shift 2
done

[[ $EUID == 0 ]] || die "run this as root"
for tool in pvesh pveum qm pvesm; do command -v "$tool" >/dev/null || die "$tool is missing. This has to run on the Proxmox server itself."; done
for tool in curl jq nft openssl python3 ssh ssh-keygen; do command -v "$tool" >/dev/null || die "$tool is missing. Install it and run this again: apt install curl jq nftables openssl python3 openssh-client"; done
version=$(pvesh get /version --output-format json | jq -r .version)
[[ "$version" =~ ^(9|[1-9][0-9]+)\. ]] || die "this needs Proxmox VE 9 or later; here is $version. Older versions let a token create privileged containers, which can reach the server."
[[ "$(uname -m)" == x86_64 ]] || die "this needs an x86_64 server"
node=$(hostname -s)
guests() { pvesh get /cluster/resources --type vm --output-format json; }
has_guest() { guests | jq -e --argjson id "$1" 'any(.[]; .vmid == $id)' >/dev/null; }
is_number() { [[ "$1" =~ ^[1-9][0-9]{2,8}$ ]] || die "not a VM number: $1"; }
is_number "$vmid"; is_number "$tmpl"
[[ "$vmid" != "$tmpl" ]] || die "--vmid and --template-id have to differ"
have() { pvesh get "$1" --output-format json 2>/dev/null | jq -e "any(.[]; $2)" >/dev/null; }
net_of() { python3 -c 'import ipaddress,sys; print(ipaddress.ip_interface(sys.argv[1]).network)' "$1"; }

acl() { # PATH ROLE: for the user and for its token, which needs its own
  pveum acl modify "$1" --users "$PVE_USER" --roles "$2" --propagate "${3:-0}"
  pveum acl modify "$1" --tokens "$PVE_USER!$TOKEN" --roles "$2" --propagate "${3:-0}"
}

# The line that lets the OpenCode VM reach LiteLLM.
litellm_rule() { # URL or nothing
  local host=${1#*://} port ip
  [[ -n "$host" ]] || { echo "    # litellm: none"; return; }
  case "$host" in *:*) port=${host##*:} ;; *) port=80; [[ "$1" != https:* ]] || port=443 ;; esac
  ip=${host%:*}
  [[ "$ip" =~ ^[0-9.]+$ ]] || ip=$(getent ahostsv4 "$ip" | awk 'NR == 1 {print $1}')
  [[ -n "$ip" ]] || die "can't find the address of $host"
  echo "    ip daddr $ip tcp dport $port accept # litellm"
}

# --- LiteLLM was added or moved
if [[ "$action" == allow-litellm ]]; then
  litellm=${litellm%/v1}
  [[ "$litellm" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "not an address: $litellm"
  grep -q '# litellm' "/etc/$GUARD_RULES" 2>/dev/null || die "run the setup first"
  rule=$(litellm_rule "$litellm")
  sed "s|^.*# litellm.*\$|$rule|" "/etc/$GUARD_RULES" >"/etc/$GUARD_RULES.new"
  nft -c -f "/etc/$GUARD_RULES.new"
  mv "/etc/$GUARD_RULES.new" "/etc/$GUARD_RULES"
  nft -f "/etc/$GUARD_RULES"
  echo "The OpenCode VM can now reach $litellm. Connect it there: sudo bash new/proxmox/vm/setup.sh --litellm $litellm"
  exit 0
fi

# --- one more template
if [[ "$action" == allow-template ]]; then
  is_number "$extra"
  have /access/users ".userid == \"$PVE_USER\"" || die "run the setup first"
  conf=$(qm config "$extra") || die "there is no VM $extra on this server"
  grep -qx 'template: 1' <<<"$conf" || die "VM $extra is not a template. Turn it into one first: qm template $extra"
  nets=$(grep -E '^net[0-9]+:' <<<"$conf" || true)
  [[ -n "$nets" ]] || die "template $extra has no network card. Add one: qm set $extra --net0 virtio,bridge=$VNET"
  while read -r line; do
    [[ ",${line#*: }," == *",bridge=$VNET,"* ]] || die "template $extra has a network card outside the lab ($line). Its copies would be on that network. Change it: qm set $extra --${line%%:*} virtio,bridge=$VNET"
  done <<<"$nets"
  ! grep -qE '^(hostpci|usb|virtiofs)[0-9]+:|^(args|hookscript):' <<<"$conf" || die "template $extra passes devices or settings of this server on. Its copies would too."
  grep -q '^scsi0:' <<<"$conf" || die "template $extra has no disk at scsi0, which is where the lab's settings expect it"
  ! grep -qE '^agent:.*(^agent: |enabled=)1' <<<"$conf" || die "template $extra has the guest agent on. OpenCode may not use that, and would wait for it. Turn it off: qm set $extra --agent 0"
  grep -qE '^ide2:.*cloudinit' <<<"$conf" || echo "Note: template $extra has no cloud-init drive at ide2, so its copies may not get their address and SSH key."
  acl "/vms/$extra" OpenCodeTemplate
  echo "OpenCode can now clone template $extra. Tell it the number, what system it is, its user name, and its disk size ($(sed -n 's/^scsi0:.*size=\([^,]*\).*/\1/p' <<<"$conf"); a copy can't be smaller)."
  exit 0
fi

# --- undo
if [[ "$action" == remove ]]; then
  members=$(pvesh get "/pools/$POOL" --output-format json 2>/dev/null | jq -r '.members[]? | select(.vmid) | "\(.vmid) \(.name)"' || true)
  [[ -z "$members" ]] || die "these lab VMs are still there; remove them first (an empty list and "lab apply", or the web page):"$'\n'"$members"
  ours=""
  for id in $(guests | jq -r --arg n "$node" '.[] | select(.type == "qemu" and .node == $n) | .vmid'); do
    ! qm config "$id" 2>/dev/null | grep -qE '^description: opencode-lab(:|%3A)' || ours+=" $id"
  done
  echo "This deletes, with no way back:"
  for id in $ours; do echo "  VM $id ($(qm config "$id" | sed -n 's/^name: //p')) and its disks"; done
  echo "  user $PVE_USER and its token, the roles OpenCode*, pool $POOL, network $VNET and its firewall"
  echo "Anything in the OpenCode VM that is not in Git elsewhere is lost."
  read -rp "Type 'delete' to go on: " answer
  [[ "$answer" == delete ]] || die "nothing was changed"
  for id in $ours; do
    qm set "$id" --protection 0 >/dev/null
    qm stop "$id" >/dev/null 2>&1 || true
    qm destroy "$id" --purge 1
  done
  ! have /access/users ".userid == \"$PVE_USER\"" || pveum user delete "$PVE_USER"
  for r in OpenCodeLab OpenCodeStorage OpenCodeTemplate OpenCodeNet; do
    ! have /access/roles ".roleid == \"$r\"" || pveum role delete "$r"
  done
  ! have /pools ".poolid == \"$POOL\"" || pvesh delete "/pools/$POOL"
  if have /cluster/sdn/vnets ".vnet == \"$VNET\" and .zone == \"$ZONE\""; then pvesh delete "/cluster/sdn/vnets/$VNET"; fi
  if have /cluster/sdn/zones ".zone == \"$ZONE\""; then pvesh delete "/cluster/sdn/zones/$ZONE"; pvesh set /cluster/sdn; fi
  systemctl disable -q --now "$GUARD" 2>/dev/null || true
  rm -f "/etc/systemd/system/$GUARD" "/etc/$GUARD_RULES"
  systemctl daemon-reload
  echo "Removed. If the VM was in Tailscale, delete it there too: https://login.tailscale.com/admin/machines"
  exit 0
fi

# --- settings
ask() { # VARIABLE QUESTION DEFAULT
  [[ -z "${!1}" ]] || return 0
  local reply=""
  if [[ -t 0 ]]; then read -rp "$2${3:+ [$3]}: " reply; fi
  printf -v "$1" %s "${reply:-$3}"
}
ip -d -j link show "$bridge" 2>/dev/null | jq -e '.[0].linkinfo.info_kind | . == "bridge" or . == "openvswitch"' >/dev/null || die "there is no bridge $bridge here. Name that of your home network with --bridge."
home_dev=$(ip -4 -j route show default | jq -r '.[0].dev // empty')
host_cidr=$(ip -4 -j addr show "${home_dev:-$bridge}" | jq -r '[.[].addr_info[] | select(.scope == "global")][0] | select(.) | "\(.local)/\(.prefixlen)"')
[[ -n "$host_cidr" ]] || die "can't find this server's own address"
[[ -n "$vlan" || "$home_dev" != "$bridge".* ]] || vlan=${home_dev#"$bridge".}
[[ -z "$vlan" || "$vlan" =~ ^[0-9]{1,4}$ ]] || die "not a VLAN number: $vlan"
[[ -n "$dns" ]] || dns=$(awk '$1 == "nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^(127|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\./ {print $2; exit}' /etc/resolv.conf)
host_ip=${host_cidr%/*}
ask ip "Free, fixed address for the OpenCode VM, outside your router's DHCP range (this server is $host_cidr)" ""
[[ "$ip" == */* || -z "$ip" ]] || ip+=/${host_cidr#*/}
[[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || die "no usable address: '$ip'. Give one such as --ip 192.168.1.50/24"
net=$(net_of "$ip") || die "not an address: $ip"
[[ "$net" == "$(net_of "$host_cidr")" ]] || die "$ip is not in this server's network ($(net_of "$host_cidr")), and the VM has to reach this server."
[[ "$net" != "$LAB_NET."* ]] || die "your network overlaps the lab's ($LAB_NET.0/24). Change LAB_NET in this script and in proxmox/lab."
vm_ip=${ip%/*}
ask gateway "Your router" "$(ip -4 -j route show default | jq -r '.[0].gateway // empty')"
[[ "$gateway" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "no usable router address: '$gateway' (--gateway)"
dns=${dns:-$gateway}
[[ "$dns" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || die "not an address: $dns (--dns)"
allow=${allow:-$net}
net_of "$allow" >/dev/null 2>&1 || die "not a network: $allow (--allow-from)"
if [[ -z "$storage" ]]; then
  storage=$(pvesm status --content images --enabled 1 | awk 'NR > 1 && $3 == "active" {print $1}' | grep -xE 'local-(zfs|lvm)' | head -n 1 || true)
  ask storage "Storage for the VM disks (see: pvesm status)" ""
fi
pvesm status --content images --enabled 1 2>/dev/null | awk 'NR > 1 && $3 == "active" {print $1}' | grep -qxF -- "$storage" || die "no active storage '$storage' for VM disks (--storage; see: pvesm status)"
# Snapshots need qcow2 on storages that keep disks as files.
storage_type=$(pvesm status --storage "$storage" | awk 'NR == 2 {print $2}')
case "$storage_type" in dir | nfs | cifs) format=,format=qcow2 ;; *) format="" ;; esac
if [[ -n "$keyfile" ]]; then pubkey=$(cat "$keyfile"); else pubkey=""; ask pubkey "Your public SSH key (one line, starts with ssh-ed25519 or similar)" ""; fi
[[ "$pubkey" != *"PRIVATE KEY"* ]] || die "that is a private key. Give the .pub file."
if [[ "$pubkey" == *$'\n'* ]] || ! ssh-keygen -lf - <<<"$pubkey" >/dev/null 2>&1; then die "no usable public key. Make one on your computer with: ssh-keygen -t ed25519"; fi
ask litellm "LiteLLM's address, such as http://192.168.1.2:4000 (Enter to add it later)" ""
litellm=${litellm%/}; litellm=${litellm%/v1}
[[ -z "$litellm" || "$litellm" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "not an address: $litellm"
[[ "$litellm" != *.local && "$litellm" != *.local:* ]] || die "the VM can't look up .local names. Give LiteLLM's IP address."
litellm_key=""
if [[ -n "$litellm" && "$action" == install ]]; then
  if [[ -t 0 ]]; then read -rsp "LiteLLM key for OpenCode, not shown (the private one keeps work on the private models): " litellm_key; echo; else litellm_key=${LITELLM_KEY:-}; fi
  [[ "$litellm_key" =~ ^[A-Za-z0-9._-]+$ ]] || die "no usable key. On the Pi: sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY"
  code=$(printf 'header = "Authorization: Bearer %s"\n' "$litellm_key" | curl -s -m 20 --noproxy '*' -K - -o /dev/null -w '%{http_code}' "$litellm/v1/models" || true)
  case "$code" in 200) ;; 401 | 403) die "LiteLLM does not accept this key" ;; *) die "LiteLLM does not answer at $litellm. On the Pi: install.sh --lan --opencode. Or press Enter at its address and connect it later." ;; esac
fi

guard_rule=$(litellm_rule "$litellm")

# --- nothing of this may be there already
taken=$(guests | jq -r --argjson f "$FIRST_ID" '[.[].vmid | select(. >= $f + 10 and . <= $f + 199)] | join(" ")')
[[ -z "$taken" ]] || die "lab VMs get the numbers $((FIRST_ID + 10)) to $((FIRST_ID + 199)), but these are taken: $taken. Change FIRST_ID in this script."
for id in "$vmid" "$tmpl"; do ! has_guest "$id" || die "there is a VM or container $id already. After an unfinished run: --remove. Otherwise choose other numbers with --vmid and --template-id."; done
! have /access/users ".userid == \"$PVE_USER\"" || die "the user $PVE_USER is there already. After an unfinished run: --remove."
! have /pools ".poolid == \"$POOL\"" || die "the pool $POOL is there already. After an unfinished run: --remove."
! have /cluster/sdn/vnets ".vnet == \"$VNET\"" || die "a network $VNET is there already. After an unfinished run: --remove."
! have /cluster/sdn/zones ".zone == \"$ZONE\"" || die "a network zone $ZONE is there already. After an unfinished run: --remove."
# Applying the lab's network applies every network change that waits. Those are not ours to apply.
[[ ! -e /etc/network/interfaces.new ]] || die "this server has network changes that are not applied yet (Node > Network). Apply or revert them first."
for what in zones vnets controllers; do
  ! pvesh get "/cluster/sdn/$what" --pending 1 --output-format json | jq -e 'any(.[]; .state)' >/dev/null || die "there are SDN changes that are not applied yet (Datacenter > SDN). Apply or revert them first."
done
grep -qE '^source(-directory)? +/etc/network/interfaces\.d' /etc/network/interfaces || die "/etc/network/interfaces lacks the line: source /etc/network/interfaces.d/*  (Proxmox's default; the lab's network needs it)"
if ping -c 1 -W 1 "$vm_ip" >/dev/null 2>&1; then die "$vm_ip is in use already"; fi
# The name in this server's certificate, by which the VM will call it.
cert=/etc/pve/local/pveproxy-ssl.pem; [[ -s "$cert" ]] || cert=/etc/pve/local/pve-ssl.pem
api_name=$(openssl x509 -in "$cert" -noout -ext subjectAltName | grep -o 'DNS:[^,]*' | sed 's/DNS://' | grep -vx localhost | grep -v '\*' | head -n 1 || true)
[[ -n "$api_name" ]] || die "no host name in $cert"
work=$(mktemp -d -p /var/tmp)
trap 'rm -rf "$work"' EXIT
cat /etc/ssl/certs/ca-certificates.crt /etc/pve/pve-root-ca.pem >"$work/ca.pem"
curl -sS -o /dev/null -m 10 --noproxy '*' --cacert "$work/ca.pem" --resolve "$api_name:8006:$host_ip" "https://$api_name:8006/" || die "can't check this server's certificate under the name $api_name. Renew it with: pvecm updatecerts --force"

cat <<T

This will create, on $node:
  network   $VNET, with nothing on it but lab VMs and the OpenCode VM (applying it reloads this server's network settings)
  template  $tmpl  Ubuntu 26.04, for lab VMs
  VM        $vmid   OpenCode at $ip on $bridge${vlan:+ (VLAN $vlan)}, 2 cores, 4 GB memory, up to 32 GB on $storage, starts with the server
  pool      $POOL, user $PVE_USER with a token for VMs in that pool only

  OpenCode opens $(if [[ "$http" == yes ]]; then echo "at http://$vm_ip:4096 for $allow, with a password but not encrypted"; else echo "over HTTPS on your own devices, after you log in to Tailscale in the VM (--http-at-home for plain HTTP)"; fi)
  Models come from ${litellm:-(not set up yet)}
  Lab VMs reach each other, but not your home network, this server or, until you allow it, the internet
  Firewall rules on this server keep the OpenCode VM from everything at home but LiteLLM, DNS and this server's API
T
free_disk=$(pvesm status --storage "$storage" | awk 'NR == 2 {print int($6 / 1048576)}')
free_memory=$(awk '$1 == "MemAvailable:" {print int($2 / 1024)}' /proc/meminfo)
echo "  Free now: $free_disk GB on $storage, $free_memory MB of memory"
(( free_disk >= 60 )) || echo "  Note: that is little disk space. This needs up to 36 GB, and each lab VM up to 20 GB."
(( free_memory >= 6144 )) || echo "  Note: that is little memory. The OpenCode VM takes up to 4 GB, and each lab VM 2 GB."
! ip -d -j link show "$bridge" | jq -e '.[0].linkinfo.info_kind == "openvswitch"' >/dev/null || echo "  Note: $bridge is an Open vSwitch bridge, which passes this server's firewall. Only the VM's own firewall keeps it from your home network."
[[ "$storage_type" != lvm ]] || echo "  Note: $storage is plain LVM, where snapshots usually don't work. --storage picks another."
! pvesh get /cluster/status --output-format json | jq -e 'any(.[]; .type == "cluster")' >/dev/null || echo "  Note: this server is in a cluster. Applying the lab's network reloads the network settings of every node, and any changes that wait there."
[[ "$action" != dry-run ]] || { echo; echo "Dry run: nothing was changed."; exit 0; }
if (( ! yes )); then read -rp "Go on? [y/N] " answer; [[ "$answer" == [yY]* ]] || die "nothing was changed"; fi
trap 'rm -rf "$work"; echo "STOPPED half-way. To clean up: bash proxmox/install.sh --remove --vmid $vmid --template-id $tmpl" >&2' EXIT

say "Downloading Ubuntu"
curl -fL --retry 3 --speed-limit 10000 --speed-time 30 -o "$work/ubuntu.qcow2" "$UBUNTU_IMAGE_URL"
echo "$UBUNTU_IMAGE_SHA256  $work/ubuntu.qcow2" | sha256sum -c --quiet || die "the Ubuntu image is not the expected one"

say "Making the lab network"
# A bridge gives this server an IPv6 address on it by itself. These rules keep
# lab VMs from reaching the server by that, or by any other address.
# The second table is for the OpenCode VM, in case its own firewall is ever
# passed. It looks at nothing but what comes out of that VM's home network card,
# and keeps no state, so that no other guest is affected.
cat >"/etc/$GUARD_RULES" <<N
table inet opencode_lab_guard
delete table inet opencode_lab_guard
table inet opencode_lab_guard {
  chain input { type filter hook input priority raw; policy accept; iifname "$VNET" drop; }
  chain output { type filter hook output priority raw; policy accept; oifname "$VNET" drop; }
  chain forward {
    type filter hook forward priority raw; policy accept;
    iifname "$VNET" oifname != "$VNET" drop
    iifname != "$VNET" oifname "$VNET" drop
  }
}
table bridge opencode_lab_vm
delete table bridge opencode_lab_vm
table bridge opencode_lab_vm {
  chain prerouting { type filter hook prerouting priority -300; policy accept; iifname "tap${vmid}i0" jump vm; }
  chain vm {
    ether type arp arp saddr ip { 0.0.0.0, $vm_ip } accept
    ether type != ip drop
    ip saddr != $vm_ip drop
    # answers to devices that connected to the VM
    tcp flags & (syn | ack) != syn accept
    icmp type { echo-reply, destination-unreachable, time-exceeded } accept
    ip daddr $host_ip tcp dport 8006 accept
$guard_rule
    ip daddr $dns meta l4proto { tcp, udp } th dport 53 accept
    ip daddr { $host_ip, $gateway } drop
    udp sport 41641 udp dport >= 1024 accept # Tailscale, straight to devices at home
    ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } drop
    ip daddr $net drop
  }
}
N
nft -c -f "/etc/$GUARD_RULES" || die "this server's firewall does not take the rules in /etc/$GUARD_RULES"
cat >"/etc/systemd/system/$GUARD" <<U
[Unit]
Description=Keep OpenCode's VMs away from this server and the home network
DefaultDependencies=no
After=local-fs.target nftables.service
# Restarting that one clears all rules, these too.
PartOf=nftables.service
Before=network-pre.target shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/$GUARD_RULES
ExecStop=/usr/sbin/nft delete table inet opencode_lab_guard
ExecStop=/usr/sbin/nft delete table bridge opencode_lab_vm

[Install]
WantedBy=sysinit.target
U
systemctl daemon-reload
systemctl enable -q --now "$GUARD"
pvesh create /cluster/sdn/zones --zone "$ZONE" --type simple --nodes "$node"
pvesh create /cluster/sdn/vnets --vnet "$VNET" --zone "$ZONE" --alias "OpenCode lab, closed off"
pvesh set /cluster/sdn
for (( i = 0; ; i++ )); do
  ! ip link show "$VNET" >/dev/null 2>&1 || break
  (( i < 30 )) || die "the network $VNET did not come up (Datacenter > SDN shows why)"
  sleep 1
done
[[ -z "$(ip -4 -o addr show "$VNET")" ]] || die "$VNET has an address on this server, so lab VMs could reach it"

say "Making the template"
qm create "$tmpl" --name lab-ubuntu-2604 --description "opencode-lab: template for lab VMs, made by proxmox/install.sh" \
  --ostype l26 --cpu host --cores 2 --memory 2048 --scsihw virtio-scsi-single \
  --scsi0 "$storage:0,import-from=$work/ubuntu.qcow2$format,discard=on,iothread=1" --ide2 "$storage:cloudinit" \
  --boot order=scsi0 --serial0 socket --vga serial0 --net0 "virtio,bridge=$VNET" --ciupgrade 0
qm template "$tmpl"

say "Making the user and its token"
pvesh create /pools --poolid "$POOL" --comment "VMs that OpenCode may change"
pveum role add OpenCodeLab --privs "$ROLE_LAB"
pveum role add OpenCodeStorage --privs "$ROLE_STORAGE"
pveum role add OpenCodeTemplate --privs "$ROLE_TEMPLATE"
pveum role add OpenCodeNet --privs "$ROLE_NET"
pveum user add "$PVE_USER" --comment "OpenCode's lab VMs; no password, token only"
token=$(pveum user token add "$PVE_USER" "$TOKEN" --privsep 1 --output-format json | jq -r .value)
[[ -n "$token" && "$token" != null ]] || die "no token"
acl "/pool/$POOL" OpenCodeLab 1
acl "/storage/$storage" OpenCodeStorage
acl "/vms/$tmpl" OpenCodeTemplate
acl "/sdn/zones/$ZONE/$VNET" OpenCodeNet

say "Making the OpenCode VM"
# A second key, for this run only; vm/setup.sh deletes it at the end.
ssh-keygen -q -t ed25519 -N '' -C opencode-install -f "$work/key"
printf '%s\n' "$pubkey" "$(cat "$work/key.pub")" >"$work/keys"
qm create "$vmid" --name opencode --description "opencode-lab: runs OpenCode, made by proxmox/install.sh. Not in the pool, so that OpenCode can't change it." \
  --ostype l26 --cpu host --cores 2 --memory 4096 --scsihw virtio-scsi-single --agent enabled=1 --onboot 1 \
  --scsi0 "$storage:0,import-from=$work/ubuntu.qcow2$format,discard=on,iothread=1" --ide2 "$storage:cloudinit" \
  --boot order=scsi0 --serial0 socket --vga serial0 \
  --net0 "virtio,bridge=$bridge${vlan:+,tag=$vlan}" --net1 "virtio,bridge=$VNET" \
  --ciuser "$ADMIN" --sshkeys "$work/keys" --ciupgrade 0 \
  --ipconfig0 "ip=$ip,gw=$gateway" --ipconfig1 "ip=$LAB_NET.1/24" --nameserver "$dns"
qm disk resize "$vmid" scsi0 32G
qm start "$vmid"

ssh_vm() { ssh -i "$work/key" -o IdentitiesOnly=yes -o UserKnownHostsFile="$work/known" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o ServerAliveInterval=15 -o LogLevel=ERROR "$ADMIN@$vm_ip" "$@"; }
echo "Waiting for it to start"
for (( i = 0; ; i++ )); do
  ! ssh_vm true 2>/dev/null </dev/null || break
  qm status "$vmid" | grep -q running || die "the VM stopped; its console shows why (qm terminal $vmid)"
  # On a slow first start, Ubuntu can fail to name its network cards. The next start gets it right.
  (( i != 25 )) || qm reset "$vmid"
  (( i < 75 )) || die "no answer from $vm_ip. Look at its console: qm terminal $vmid"
  sleep 3
done

say "Setting up OpenCode in it"
{
  printf '%s=%q\n' LAB_NET "$LAB_NET" LAN_IP "$vm_ip" ALLOW_FROM "$allow" ADMIN "$ADMIN" \
    PVE_NAME "$api_name" PVE_IP "$host_ip" PVE_NODE "$node" PVE_POOL "$POOL" PVE_STORAGE "$storage" PVE_TEMPLATE "$tmpl" PVE_FIRST_ID "$FIRST_ID" \
    LITELLM_URL "$litellm" HTTP_AT_HOME "$http"
} >"$work/lab.env"
printf '%s' "$PVE_USER!$TOKEN=$token" >"$work/token"
printf '%s' "$litellm_key" >"$work/litellm-key"
printf '%s\n' "$pubkey" >"$work/admin.pub"
# The secrets go through SSH's input, so that they are on no command line.
tar -C "$work" -c lab.env token litellm-key admin.pub ca.pem | ssh_vm 'umask 077; mkdir -p new/in && tar -x -C new/in'
tar -C .. -c proxmox deploy/opencode | ssh_vm 'tar -x -C new'
ssh_vm "sudo bash new/proxmox/vm/setup.sh --from new/in" </dev/null
qm set "$vmid" --sshkeys "$work/admin.pub" >/dev/null
qm set "$vmid" --protection 1 >/dev/null
trap 'rm -rf "$work"' EXIT

cat <<T

Done. Log in from your computer with:  ssh $ADMIN@$vm_ip
To connect a phone, tablet or browser, run there:  sudo $(if [[ "$http" == yes ]]; then echo opencode-pair; else echo opencode-tailscale; fi)
T
