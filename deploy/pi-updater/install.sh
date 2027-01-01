#!/usr/bin/env bash
# Install LiteLLM, its egress proxy and Open WebUI with verified automatic updates, in one run:
#
#   sudo bash deploy/pi-updater/install.sh
#
# What it does, asking before each change outside its own files:
#   1. installs what is missing: curl, jq, git, openssl and cosign (the version
#      pinned below, checked against the hashes in this file). Docker must be
#      there already.
#   2. checks the Pi: 64-bit system, free disk, and whether the kernel enforces
#      the containers' memory limits
#   3. installs litellm-update.sh, verify-image.sh and the settings file
#      /etc/litellm-updater.env
#   4. with no stack in --dir yet: makes the secrets, asks for your provider
#      keys, verifies the newest release and starts it, behind a proxy that
#      connects only to the hosts in egress-allow.txt. A stack that is there
#      already is kept as it is (but see --egress). One made by the first
#      version of this setup, which ran LiteLLM's own image, is moved to this
#      version after asking: keys, budgets and database stay.
#   5. adds Open WebUI, the chat page: verifies its newest release, makes it a
#      LiteLLM key with its own budget, and an administrator account
#   6. with --opencode: sets the stack up for OpenCode (see there)
#   7. runs the updater once, then enables its daily timer
#
# Safe to run again, to update the installed scripts: it keeps the stack, the
# secrets and the settings that are not given again.
#
# options:
#   --set-key NAME      only store a provider key, such as ANTHROPIC_API_KEY,
#                       and restart LiteLLM. It asks for the key without
#                       showing it (or reads it from a pipe).
#   --dir PATH          folder for the stack (default /opt/stacks/litellm)
#   --lan               let other devices on your network use LiteLLM, port 4000,
#                       at this machine's address there. A new stack does this
#                       unless you say no; an existing one only with this option.
#                       Run it again when the address has changed.
#   --lan-ip ADDR       the same, at this IPv4 address of the host
#   --local-only        only this machine can use LiteLLM
#   --no-webui          LiteLLM only
#   --webui             add Open WebUI to a stack that runs without it
#   --egress            put an existing stack that runs without the egress proxy
#                       behind it. Replaces compose.yaml with this version's,
#                       keeping the releases, .env and data, and adds the key
#                       filter to config.yaml. The old files are kept.
#   --opencode          let OpenCode on your computer use the stack: adds
#                       DeepInfra and Tinfoil to config.yaml and the allowed
#                       hosts, asks for the provider keys that are missing, starts
#                       the Tinfoil proxy if there is a key for it, and makes a
#                       LiteLLM key for OpenCode with its own budget, and with
#                       Tinfoil a second one for the private models only. For a
#                       new or an existing stack (includes --egress). Run it
#                       again after adding a provider key.
#   --opencode-budget USD  what each of these keys may spend per 30 days (default 20)
#   --webui-lan-ip ADDR also publish Open WebUI, port 3000, on this IPv4 address
#                       of the host (default: this machine only)
#   --webui-budget USD  what Open WebUI may spend per 30 days (default 10)
#   --mode MODE         update (default) or notify: only report a new release
#   --soak-hours N      install a release only once it is N hours old (default 24)
#   --update-time HH:MM when the daily check runs (default 06:15)
#   --notify URL        ntfy-style URL that gets a message after each update,
#                       warning and failure
#   --ping URL          dead-man's switch pinged after each run (healthchecks.io)
#   --no-timer          do not install the timer
#   --yes               no questions: take the default answer to each
set -euo pipefail

# cosign verifies everything else, so it is not taken from "latest" with the
# checksum file next to it. To move the pin, check the new binaries against
# Sigstore's own signature first (cosign verify-blob, identity
# keyless@projectsigstore.iam.gserviceaccount.com, issuer
# https://accounts.google.com), then update the version and both hashes.
COSIGN_VERSION=v3.1.6
cosign_sha256() {
  case "$1" in
    amd64) echo 318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6 ;;
    arm64) echo bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334 ;;
  esac
}
CONF=/etc/litellm-updater.env
UPDATER=/usr/local/sbin/litellm-update.sh
LIB=/usr/local/lib/litellm
REPO_URL=https://github.com/benheise/hardened-litellm
UNITS=/etc/systemd/system

WEBUI_IMAGE=ghcr.io/benheise/hardened-open-webui
EGRESS_IMAGE=ghcr.io/benheise/hardened-egress
TINFOIL_IMAGE=ghcr.io/benheise/hardened-tinfoil-proxy
FIRST_IMAGE=ghcr.io/berriai/litellm # what the first version of this setup ran
DIR=/opt/stacks/litellm YES=0 TIMER=1 IMAGE=ghcr.io/benheise/hardened-litellm
EGRESS=0 FIRST=0 OPENCODE=0 OPENCODE_BUDGET="" WEBUI="" WEBUI_LAN_IP="" WEBUI_BUDGET=10
LAN_IP="" MODE="" SOAK="" UPDATE_TIME="" NOTIFY="" PING="" SET_KEY=""
args=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --set-key) SET_KEY=${2:?--set-key needs a name such as ANTHROPIC_API_KEY}; shift 2 ;;
    --dir) DIR=${2:?--dir needs a value}; shift 2 ;;
    --lan) LAN_IP=auto; shift ;;
    --local-only) LAN_IP=none; shift ;;
    --lan-ip) LAN_IP=${2:?--lan-ip needs an address}; shift 2 ;;
    --webui) WEBUI=1; shift ;;
    --egress) EGRESS=1; shift ;;
    --opencode) OPENCODE=1 EGRESS=1; shift ;;
    --opencode-budget) OPENCODE_BUDGET=${2:?--opencode-budget needs an amount}; shift 2 ;;
    --no-webui) WEBUI=0; shift ;;
    --webui-lan-ip) WEBUI_LAN_IP=${2:?--webui-lan-ip needs an address}; shift 2 ;;
    --webui-budget) WEBUI_BUDGET=${2:?--webui-budget needs an amount}; shift 2 ;;
    --mode) MODE=${2:?--mode needs update or notify}; shift 2 ;;
    --soak-hours) SOAK=${2:?--soak-hours needs a number}; shift 2 ;;
    --update-time) UPDATE_TIME=${2:?--update-time needs HH:MM}; shift 2 ;;
    --notify) NOTIFY=${2:?--notify needs a URL}; shift 2 ;;
    --ping) PING=${2:?--ping needs a URL}; shift 2 ;;
    --no-timer) TIMER=0; shift ;;
    --yes | -y) YES=1; shift ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

trap 'printf "\nSTOPPED: unexpected error at line %s of install.sh (command: %s)\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
n=0
step() { n=$((n + 1)); printf '\n[%d] %s\n' "$n" "$*"; }
ok() { printf '    ok   %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '    !    %s\n' "$*" >&2; }
die() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
ask() { # question [y|n] -> true for yes; --yes takes the default
  local def=${2:-y} hint a
  [ "$def" = y ] && hint="[Y/n]" || hint="[y/N]"
  if [ "$YES" = 1 ]; then
    printf '    ?    %s %s -> %s (--yes)\n' "$1" "$hint" "$def"
    [ "$def" = y ]; return
  fi
  { : </dev/tty; } 2>/dev/null || die "this step needs an answer and there is no terminal. Run again with --yes to accept the defaults."
  printf '    ?    %s %s ' "$1" "$hint" >/dev/tty
  read -r a </dev/tty || a=""
  case "${a:-$def}" in [Yy]*) return 0 ;; *) return 1 ;; esac
}
is_ipv4() {
  local o
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do [ "$o" -le 255 ] || return 1; done
}
conf_get() { # the last line counts and quotes are dropped, as in litellm-update.sh
  sed -n "s/^[[:space:]]*$1=//p" "$CONF" 2>/dev/null | tail -1 | sed "s/[[:space:]]*\$//; s/^\"\(.*\)\"\$/\1/; s/^'\(.*\)'\$/\1/"
}
conf_set() { # KEY VALUE: replace the line, or its commented example, or append
  local tmp
  tmp=$(mktemp)
  K="$1" V="$2" awk '
    BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"] }
    { line[NR] = $0
      if (index($0, k "=") == 1) at = NR
      else if (!at && !c && index($0, "#" k "=") == 1) c = NR }
    END { if (!at) at = c
      for (i = 1; i <= NR; i++) print (i == at ? k "=" v : line[i])
      if (!at) print k "=" v }' "$CONF" > "$tmp"
  cat "$tmp" > "$CONF"
  rm -f "$tmp"
}

# ------------------------------------------------------------------- arguments
case "$DIR" in *[[:space:]]*) die "--dir must not contain spaces" ;; /*) ;; *) die "--dir must be an absolute path" ;; esac
DIR=${DIR%/}
[ -n "$DIR" ] || die "--dir must not be /"
for a in "$LAN_IP" "$WEBUI_LAN_IP"; do
  case "$a" in "" | auto | none) continue ;; esac
  is_ipv4 "$a" || die "--lan-ip and --webui-lan-ip take an IPv4 address"
  [ "$a" != 0.0.0.0 ] || die "0.0.0.0 would open the port on every interface; give the host's LAN address"
done
[[ "$WEBUI_BUDGET" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--webui-budget takes an amount in USD, such as 10"
[ -z "$OPENCODE_BUDGET" ] || [[ "$OPENCODE_BUDGET" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--opencode-budget takes an amount in USD, such as 20"
[ -z "$OPENCODE_BUDGET" ] || [ "$OPENCODE" = 1 ] || die "--opencode-budget goes with --opencode"
case "$MODE" in "" | update | notify) ;; *) die "--mode takes update or notify" ;; esac
[ -z "$SOAK" ] || [[ "$SOAK" =~ ^(0|[1-9][0-9]{0,4})$ ]] || die "--soak-hours takes a whole number of hours"
[ -z "$UPDATE_TIME" ] || [[ "$UPDATE_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--update-time takes HH:MM (24-hour)"
for u in "$NOTIFY" "$PING"; do
  [ -z "$u" ] || [[ "$u" =~ ^https?://[^[:space:]\'\"]+$ ]] || die "--notify and --ping take an http(s) URL"
done
[ -z "$SET_KEY" ] || [[ "$SET_KEY" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "a key name looks like ANTHROPIC_API_KEY"
case "$SET_KEY" in LITELLM_* | DB_PASSWORD | DATABASE_URL | PATH | PYTHON* | LD_*) die "$SET_KEY is not a provider key" ;; esac

[ "$(uname -s)" = Linux ] || die "this installer is for Linux."
if [ "$(id -u)" -ne 0 ]; then exec sudo bash "$0" "${args[@]}"; fi
umask 077
FILE=$DIR/compose.yaml
SECRETS=$DIR/secrets

# LiteLLM and Open WebUI run as UID 65532 and Postgres as UID 70; each gets only its own folder.
put_secret() { # FILE OWNER: the value comes on stdin
  local t
  t=$(mktemp "$SECRETS/.new.XXXXXX")
  tr -d '\r\n' >"$t"
  if [ ! -s "$t" ]; then rm -f "$t"; return 1; fi
  chown "$2:$2" "$t"; chmod 0400 "$t"; mv "$t" "$1"
}
ask_key() { # NAME
  local k=""
  if [ -t 0 ]; then
    printf '    ?    %s (not shown; Enter to skip): ' "$1" >/dev/tty
    read -rs k </dev/tty || k=""
    echo >/dev/tty
  else
    IFS= read -r k || true
  fi
  [ -n "$k" ] || return 1
  printf '%s' "$k" | put_secret "$SECRETS/litellm/$1" 65532
}

if [ -n "$SET_KEY" ]; then
  [ -f "$FILE" ] || die "there is no stack in $DIR yet; run the installer without --set-key first."
  ask_key "$SET_KEY" || die "no key given; nothing was changed."
  docker compose -p litellm -f "$FILE" restart litellm >/dev/null 2>&1 || die "the key is stored, but LiteLLM could not be restarted."
  ok "$SET_KEY stored; LiteLLM is restarting (about a minute)"
  case "$SET_KEY" in ANTHROPIC_API_KEY | OPENAI_API_KEY | GEMINI_API_KEY) ;;
    TINFOIL_API_KEY) note "Requests to Tinfoil go through its proxy, which --opencode starts." ;;
    *) [ ! -f "$DIR/egress-allow.txt" ] || note "Is the provider's address in $DIR/egress-allow.txt? LiteLLM can't reach it otherwise." ;;
  esac
  [ ! -e "$SECRETS/opencode/LITELLM_KEY" ] || note "To use its models in OpenCode, run this script with --opencode, then OpenCode's setup script again."
  exit 0
fi

case "$(uname -m)" in
  aarch64 | arm64) ARCH=arm64 ;;
  x86_64) ARCH=amd64 ;;
  *) die "unsupported CPU '$(uname -m)'. LiteLLM is built for arm64 and amd64 (a 64-bit OS is needed on a Raspberry Pi)." ;;
esac
lan_address() { # this host's address on the network that its router is in
  local dev
  dev=$(ip -4 route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | grep -Ev '^(tun|tap|wg|ppp|tailscale)' | head -1 || true)
  [ -n "$dev" ] || return 0
  ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}'
}
is_private() { [[ "$1" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.) ]]; }
open_at() { # COMPOSE-FILE ENV-FILE: the addresses that port 4000 is published on
  docker compose -p litellm --project-directory "$DIR" --env-file "$2" -f "$1" config --format json 2>/dev/null |
    jq -r '.services | (.egress, .litellm) | .ports[]? | select(.target == 4000) | .host_ip // "every address"'
}
# Docker doesn't start a container on an address that this machine doesn't have
# yet, such as at a boot before the router answers, and doesn't try again. This
# lets it. It gives nobody more access.
NONLOCAL=/etc/sysctl.d/90-litellm-lan.conf
bind_early() {
  echo "net.ipv4.ip_nonlocal_bind = 1 # LiteLLM starts before the network does (hardened-litellm)" >"$NONLOCAL"
  chmod 0644 "$NONLOCAL"
  sysctl -q -p "$NONLOCAL" >/dev/null 2>&1 || warn "net.ipv4.ip_nonlocal_bind could not be set: if this machine starts before your network, run --lan again."
}
on_this_host() {
  grep -qxF "$1" <<<"$(ip -4 -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')" || die "$1 is not an address of this host."
}
port_free() {
  [ -z "$(ss -Hlnt "sport = :$1" 2>/dev/null || true)" ] || die "port $1 is already in use (sudo ss -lntp 'sport = :$1' shows by what)."
}
newest() { # IMAGE TAG-PREFIX: verifies its newest release; sets ver, digest
  local got
  ver=$(timeout 60 git ls-remote --tags --refs "$REPO_URL" "$2v*" | sed -n "s|.*refs/tags/$2\(v[0-9]*\.[0-9]*\.[0-9]*-h[0-9]*\)\$|\1|p" | sort -V | tail -1)
  [ -n "$ver" ] || die "no release of $1 found at $REPO_URL. The first build may still be running: $REPO_URL/actions"
  got=$("$LIB/verify-image.sh" "$1:$ver") || die "the image was not accepted (see above). It was not started."
  digest=$(sed -n 's/^digest //p' <<<"$got")
  ok "$ver: signed by this repository's build workflow on $(date -d "@$(sed -n 's/^signed //p' <<<"$got")" +%F)"
}
lan_line() { # NAME FILE: switch on the port line that uses NAME
  sed -i "s|^\( *\)# - \"\${$1:|\1- \"\${$1:|" "$2"
  grep -q "^ *- \"\${$1:" "$2" || die "$2 has no line for $1 to switch on."
}
# "isolated" networks need Docker 28. An older Docker refuses the word or
# ignores it; "nat" is what it did before.
gateway_mode() {
  local major
  major=$(docker version -f '{{.Server.Version}}' | cut -d. -f1)
  if [ "$major" -ge 28 ] 2>/dev/null; then return; fi
  warn "Docker is older than version 28: LiteLLM can't reach the internet, but it can still open connections to services on this machine."
  echo INTERNAL_GATEWAY_MODE=nat
}
with_profile() { # NAME: the stack's profiles, and NAME
  sed -n 's/^COMPOSE_PROFILES=//p' "$DIR/.env" 2>/dev/null | tail -1 | sed "s/[[:space:]]#.*//; s/[\"' ]//g" | tr ',' '\n' | cat - <(echo "$1") | sed '/^ *$/d' | sort -u | paste -sd, -
}
wait_until_works() { # egress|litellm|tinfoil|webui [TRIES]: one every 5 seconds
  for _ in $(seq "${2:-120}"); do
    if "$UPDATER" "--$1" --status >/dev/null 2>&1; then return 0; fi
    sleep 5
  done
  return 1
}
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
for f in deploy/stack.yml deploy/config.yaml deploy/egress-allow.txt deploy/opencode/opencode.json scripts/verify-image.sh deploy/pi-updater/litellm-update.sh \
  deploy/pi-updater/litellm-update.service deploy/pi-updater/litellm-update.timer deploy/pi-updater/litellm-updater.env.example; do
  [ -f "$SRC/$f" ] || die "$SRC/$f is missing. Run this script from the complete folder."
done

# --------------------------------------------------------------- prerequisites
step "Checking prerequisites"
pkgs=""
have curl || pkgs="$pkgs curl"
have jq || pkgs="$pkgs jq"
have git || pkgs="$pkgs git"
have openssl || pkgs="$pkgs openssl"
have flock || pkgs="$pkgs util-linux"
have ip && have ss || pkgs="$pkgs iproute2"
if [ -n "$pkgs" ]; then
  have apt-get || die "install these with your package manager and run this again:$pkgs"
  ask "Install$pkgs with apt-get?" || die "these are required:$pkgs"
  apt-get update -qq
  # shellcheck disable=SC2086  # word splitting wanted: a list of package names
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null
fi
have docker || die "Docker is not installed. See https://docs.docker.com/engine/install/"
docker info >/dev/null 2>&1 || die "Docker's service is not running. Start it (sudo systemctl start docker) and run this again."
docker compose version >/dev/null 2>&1 || die "Docker's compose plugin is missing (package docker-compose-plugin)."
docker buildx version >/dev/null 2>&1 || die "Docker's buildx plugin is missing (package docker-buildx-plugin)."
ok "curl, jq, git, openssl, Docker $(docker version -f '{{.Server.Version}}') with compose and buildx"

cosign_ok() {
  local v
  have cosign && v=$(cosign version 2>/dev/null) && grep -Eq '^GitVersion:[[:space:]]*v?([3-9]|[1-9][0-9]+)\.' <<<"$v"
}
if ! cosign_ok; then
  note "cosign 3.x is not installed (it verifies the image signatures)."
  ask "Download cosign $COSIGN_VERSION from github.com/sigstore/cosign to /usr/local/bin?" || die "cosign 3.x is required."
  t=$(mktemp -d)
  curl -fsSL --retry 3 -o "$t/cosign" "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$ARCH" ||
    die "could not download cosign $COSIGN_VERSION."
  echo "$(cosign_sha256 "$ARCH")  $t/cosign" | sha256sum -c - >/dev/null 2>&1 ||
    die "the downloaded cosign is not the $COSIGN_VERSION binary this installer pins (SHA-256 differs). Nothing was installed."
  install -m 0755 "$t/cosign" /usr/local/bin/cosign
  rm -rf "$t"
  hash -r
  cosign_ok || die "cosign was installed but does not report version 3 or newer."
fi
ok "$(cosign version 2>/dev/null | sed -n 's/^GitVersion:[[:space:]]*/cosign /p')"

step "Checking this machine"
OLD=$DIR/before-opencode
if [ -s "$OLD/compose.yaml" ]; then
  # --opencode was cut short before its checks: start from the files before it.
  cat "$OLD/compose.yaml" >"$FILE"; cat "$OLD/config.yaml" >"$DIR/config.yaml"; cat "$OLD/egress-allow.txt" >"$DIR/egress-allow.txt"; cat "$OLD/env" >"$DIR/.env"
  rm -rf "$OLD"
  docker compose -p litellm -f "$FILE" up -d --force-recreate egress litellm >/dev/null 2>&1 || die "an earlier --opencode was cut short. Its changes are undone, but the stack could not be started: docker compose -p litellm -f $FILE up -d shows why."
  note "an earlier --opencode was cut short; its changes are undone"
fi
NEW=1
if [ -e "$FILE" ]; then
  NEW=0
  if grep -q "^ *image: $IMAGE@sha256:" "$FILE"; then ok "keeping the stack in $DIR"
  elif grep -Eq "^ *image: $FIRST_IMAGE@sha256:[0-9a-f]{64} *\$" "$FILE"; then
    note "$DIR has the first version of this setup, which runs LiteLLM's own image."
    ask "Move it to the hardened image, behind the egress proxy? (keys, budgets and database stay)" || die "nothing was changed. This version's updater can't look after the first version."
    FIRST=1 EGRESS=1
  else die "$FILE runs neither $IMAGE nor $FIRST_IMAGE, pinned by digest. Nothing was changed."; fi
fi
# Raspberry Pi OS can boot with the memory controller off. Docker then ignores
# every memory limit, and says so only in "docker info".
if grep -qi "no memory limit support" <<<"$(docker info 2>/dev/null)"; then
  warn "the kernel does not enforce container memory limits, so LiteLLM could use all the Pi's memory."
  warn "To fix it, add this to the end of the one line in /boot/firmware/cmdline.txt and reboot:"
  warn "    cgroup_enable=memory cgroup_memory=1"
  ask "Continue without memory limits?" || die "nothing was changed. Run this again after the reboot."
else ok "memory limits work"; fi
mem=$(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
[ "$mem" -ge 3500 ] || warn "this machine has $mem MB of memory; LiteLLM and Postgres use about 1 GB when idle."
if [ "$NEW" = 1 ]; then
  root=$(docker info --format '{{.DockerRootDir}}')
  free=$(df -Pk "$root" | awk 'NR == 2 {print int($4 / 1048576)}')
  [ "$free" -ge 5 ] || die "only $free GB free on the disk with $root. The images need about 2.5 GB, and an update keeps two releases."
  ok "$mem MB memory, $free GB free disk"
  for c in litellm litellm-db litellm-egress; do
    ! docker inspect "$c" >/dev/null 2>&1 || die "a container named $c exists, but not from $FILE. Remove or rename it first."
  done
  ! docker volume inspect litellm_db-data >/dev/null 2>&1 ||
    die "the volume litellm_db-data is left from an earlier stack, and new secrets could not open it. Restore that stack's folder $DIR, or delete the volume if you don't need it."
  port_free 4000
fi
# Who can reach LiteLLM: LAN_IP is an address, "none" for this machine only, or
# empty to leave an existing stack as it is.
if [ "$LAN_IP" = auto ] || { [ "$NEW" = 1 ] && [ -z "$LAN_IP" ]; }; then
  a=$(lan_address)
  if is_private "$a"; then LAN_IP=$a
  elif [ "$LAN_IP" = auto ]; then die "could not tell this machine's address on your network (found: ${a:-none}). Give it with --lan-ip."
  else
    warn "this machine has no private network address (found: ${a:-none}), so only it can use LiteLLM. --lan-ip sets another address."
    LAN_IP=none
  fi
fi
if [ -n "$LAN_IP" ] && [ "$LAN_IP" != none ]; then
  on_this_host "$LAN_IP"
  is_private "$LAN_IP" || warn "$LAN_IP is not a private network address: the internet may be able to reach it."
  warn "http://$LAN_IP:4000 is not encrypted: LiteLLM keys and prompts can be read on your network, and every device there can reach the sign-in page."
  if ! ask "Let the devices on your network use LiteLLM at $LAN_IP?"; then
    if [ "$NEW" = 1 ]; then LAN_IP=none; else LAN_IP=""; fi
  fi
fi
# Open WebUI: part of a new stack unless --no-webui; added to an existing one only with --webui.
# WEBUI_PENDING: a new stack stopped before Open WebUI was added.
if [ -z "$WEBUI" ]; then
  WEBUI=$NEW
  if grep -q '^WEBUI_PENDING=1' "$DIR/.env" 2>/dev/null; then WEBUI=1; fi
fi
if [ "$WEBUI" = 1 ] && [ "$NEW" = 0 ]; then
  [ "$EGRESS" = 1 ] || grep -q '^  open-webui:' "$FILE" || die "$FILE has no open-webui service; copy it from deploy/stack.yml first, with its networks and volume."
  if grep -q '^COMPOSE_PROFILES=.*webui' "$DIR/.env" 2>/dev/null; then WEBUI=0; ok "keeping Open WebUI as it is"; fi
fi
if [ "$WEBUI" = 1 ]; then
  ! docker inspect open-webui >/dev/null 2>&1 || die "a container named open-webui exists already. Remove or rename it, or use --no-webui."
  port_free 3000
  if [ -n "$WEBUI_LAN_IP" ]; then
    on_this_host "$WEBUI_LAN_IP"
    warn "port 3000 on $WEBUI_LAN_IP is plain HTTP: passwords and chats cross your LAN unencrypted."
    ask "Publish on $WEBUI_LAN_IP?" || die "nothing was changed. Run this again without --webui-lan-ip."
  fi
elif [ -n "$WEBUI_LAN_IP" ]; then warn "--webui-lan-ip is ignored: Open WebUI is not being added now."
fi

OPENCODE_KEYS="DEEPINFRA_API_KEY TINFOIL_API_KEY ANTHROPIC_API_KEY OPENAI_API_KEY"
has_key() { [ -s "$SECRETS/litellm/$1" ]; }
any_key() { local k; for k in $OPENCODE_KEYS; do if has_key "$k"; then return 0; fi; done; return 1; }
if [ "$OPENCODE" = 1 ] && [ "$NEW" = 0 ]; then
  if [ "$YES" = 0 ]; then
    for k in $OPENCODE_KEYS; do
      if has_key "$k"; then ok "$k is there already"; else ask_key "$k" || true; fi
    done
  fi
  any_key || die "there is no provider key yet, so OpenCode would have no model. Nothing was changed. Add one with --set-key DEEPINFRA_API_KEY, or run this again without --yes."
fi

# ------------------------------------------------------------ scripts, settings
step "Installing the updater"
install -d -m 0755 "$LIB"
install -m 0755 "$SRC/scripts/verify-image.sh" "$LIB/verify-image.sh"
install -m 0755 "$SRC/deploy/pi-updater/litellm-update.sh" "$UPDATER"
if [ -e "$CONF" ]; then ok "keeping the settings in $CONF"
else install -m 0600 "$SRC/deploy/pi-updater/litellm-updater.env.example" "$CONF"; ok "settings in $CONF"; fi
chmod 0600 "$CONF"
conf_set COMPOSE_FILE "$FILE"
[ -z "$MODE" ] || conf_set MODE "$MODE"
[ -z "$SOAK" ] || conf_set MIN_RELEASE_AGE_HOURS "$SOAK"
[ -z "$NOTIFY" ] || conf_set NOTIFY_URL "$NOTIFY"
[ -z "$PING" ] || conf_set PING_URL "$PING"
ok "$UPDATER and $LIB/verify-image.sh"

# ------------------------------------------------------------------- new stack
if [ "$NEW" = 1 ]; then
  step "Verifying the newest releases"
  newest "$EGRESS_IMAGE" egress-
  egress_digest=$digest
  newest "$IMAGE" ""

  step "Setting up $DIR"
  install -d -m 0755 "$DIR"
  install -d -m 0711 "$SECRETS"
  install -d -m 0500 -o 65532 -g 65532 "$SECRETS/litellm"
  # An interrupted run can have made some already: never replace a secret.
  [ -e "$SECRETS/litellm/LITELLM_MASTER_KEY" ] || echo "sk-$(openssl rand -hex 32)" | put_secret "$SECRETS/litellm/LITELLM_MASTER_KEY" 65532
  [ -e "$SECRETS/litellm/LITELLM_SALT_KEY" ] || echo "sk-$(openssl rand -hex 32)" | put_secret "$SECRETS/litellm/LITELLM_SALT_KEY" 65532
  pw=$(openssl rand -hex 32)
  printf '%s' "$pw" | put_secret "$SECRETS/litellm/DB_PASSWORD" 65532
  printf '%s' "$pw" | put_secret "$SECRETS/db_password" 70
  unset pw
  ok "secrets made in $SECRETS"
  if [ "$YES" = 0 ]; then
    note "Provider keys. Use keys with a low spending limit, made for this Pi only."
    for k in DEEPINFRA_API_KEY $([ "$OPENCODE" = 0 ] || echo TINFOIL_API_KEY) ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY; do ask_key "$k" || true; done
  fi
  install -m 0644 "$SRC/deploy/config.yaml" "$DIR/config.yaml"
  install -m 0644 "$SRC/deploy/egress-allow.txt" "$DIR/egress-allow.txt"
  { echo COMPOSE_PROJECT_NAME=litellm; gateway_mode; [ "$LAN_IP" = none ] || echo "LITELLM_LAN_IP=$LAN_IP"; [ "$WEBUI" = 0 ] || echo WEBUI_PENDING=1; } >"$DIR/.env"
  t=$(mktemp)
  sed "s|$IMAGE@REPLACE_WITH_DIGEST|$IMAGE@$digest|; s|$EGRESS_IMAGE@REPLACE_WITH_DIGEST|$EGRESS_IMAGE@$egress_digest|" "$SRC/deploy/stack.yml" >"$t"
  if [ "$LAN_IP" != none ]; then
    lan_line LITELLM_LAN_IP "$t"
    bind_early
  fi

  step "Starting it (the images are about 600 MB to download)"
  # The compose file goes in place last: until then a new run starts over.
  docker compose -p litellm --project-directory "$DIR" -f "$t" pull -q || die "could not download the images. Run this again."
  install -m 0644 "$t" "$FILE"
  rm -f "$t"
  docker compose -p litellm -f "$FILE" up -d >/dev/null 2>&1 || die "the containers could not be started: docker compose -p litellm -f $FILE up -d shows why."
  note "waiting for it to work (the first start creates the database; allow a few minutes)"
  wait_until_works litellm || { docker logs --tail 20 litellm 2>&1 | sed 's/^/    /' >&2; die "LiteLLM did not start working within 10 minutes (its last log lines are above). After fixing it, run this again."; }
  ok "LiteLLM works: database connected, API answers"
  wait_until_works egress || die "LiteLLM works, but the egress proxy does not: docker logs litellm-egress shows why."
  ok "the egress proxy works: it refuses hosts that aren't in $DIR/egress-allow.txt"
fi

# --------------------------------------------- the proxy, for an existing stack
# The move below starts the stack with the address in .env, which can be an old one.
if [ "$NEW" = 0 ] && is_ipv4 "$LAN_IP"; then
  sed -i "s/^LITELLM_LAN_IP=.*/LITELLM_LAN_IP=$LAN_IP/" "$DIR/.env" 2>/dev/null || true
fi
if [ "$NEW" = 0 ] && ! grep -q '^  egress:' "$FILE"; then
  if [ "$EGRESS" = 0 ]; then
    warn "this stack runs without the egress proxy, so LiteLLM can connect to anywhere. To add it, run this again with --egress."
  else
    step "Putting LiteLLM behind the egress proxy"
    pin() { sed -n "s|^ *image: $1@\(sha256:[0-9a-f]\{64\}\) *\$|\1|p" "$2" | head -1; }
    ! docker inspect litellm-egress >/dev/null 2>&1 || die "a container named litellm-egress exists already. Remove or rename it."
    note "compose.yaml is replaced by this version's. Changes of your own in it are lost, except the releases, the LAN addresses and what is in .env."
    ask "Continue? (chat and API are down for a minute or two)" || die "nothing was changed."
    newest "$EGRESS_IMAGE" egress-
    egress_digest=$digest
    t=$(mktemp)
    pg_new=$(pin postgres "$SRC/deploy/stack.yml") pg_now=$(pin postgres "$FILE") llm_now=$(pin "$IMAGE" "$FILE") web_now=$(pin "$WEBUI_IMAGE" "$FILE")
    if [ "$FIRST" = 1 ]; then
      newest "$IMAGE" ""
      llm_now=$digest
      # An older LiteLLM can't use a newer one's database.
      had=$(docker run --rm --network none --entrypoint python "$FIRST_IMAGE@$(pin "$FIRST_IMAGE" "$FILE")" -c 'from importlib.metadata import version; print(version("litellm"))') ||
        die "cannot tell which LiteLLM version runs now; the stack was not changed."
      new=${ver#v} new=${new%-h*}
      [ "$(printf '%s\n' "$had" "$new" | sort -V | tail -1)" = "$new" ] || die "LiteLLM $had runs now, and the newest hardened image has $new. Run this again when a newer one is out; the stack was not changed."
      ok "LiteLLM $had now, $new after the move"
      note "downloading it (about 460 MB)"
      docker pull -q "$IMAGE@$llm_now" >/dev/null || die "could not download the image; the stack was not changed."
    fi
    [ -n "$pg_new" ] && [ -n "$pg_now" ] && [ -n "$llm_now" ] || die "cannot read the releases in $FILE; the stack was not changed."
    sed "s|$IMAGE@REPLACE_WITH_DIGEST|$IMAGE@$llm_now|; s|$EGRESS_IMAGE@REPLACE_WITH_DIGEST|$EGRESS_IMAGE@$egress_digest|; s|postgres@$pg_new|postgres@$pg_now|; s|$WEBUI_IMAGE@REPLACE_WITH_DIGEST|$WEBUI_IMAGE@${web_now:-REPLACE_WITH_DIGEST}|" \
      "$SRC/deploy/stack.yml" >"$t"
    for name in LITELLM_LAN_IP WEBUI_LAN_IP; do
      if grep -q "^ *- \"\${$name:" "$FILE"; then lan_line "$name" "$t"; fi
    done
    docker pull -q "$EGRESS_IMAGE@$egress_digest" >/dev/null || die "could not download the proxy; the stack was not changed."
    old=$DIR/before-egress
    [ ! -e "$old" ] || die "$old is left from an earlier attempt. Look at it, move it away, and run this again."
    install -d -m 0700 "$old"
    cp -p "$FILE" "$DIR/config.yaml" "$old/"
    [ ! -e "$DIR/.env" ] || cp -p "$DIR/.env" "$old/"
    if [ "$FIRST" = 1 ]; then
      # The new release changes the database's layout, so going back needs a copy.
      { docker compose -p litellm -f "$FILE" up -d --wait db >/dev/null 2>&1 &&
        docker exec litellm-db pg_dump -U litellm -Fc litellm >"$old/litellm.dump" && [ -s "$old/litellm.dump" ]; } ||
        { rm -rf "$old"; die "could not save the database (docker logs litellm-db shows why); the stack was not changed."; }
      ok "database saved to $old/litellm.dump"
    fi
    own_list=1
    [ -e "$DIR/egress-allow.txt" ] || { own_list=0; install -m 0644 "$SRC/deploy/egress-allow.txt" "$DIR/egress-allow.txt"; }
    if grep -Eq '^[[:space:]]*(- *)?"?api_base' "$DIR/config.yaml"; then
      warn "config.yaml names servers of its own (api_base). Add their addresses to $DIR/egress-allow.txt, then: docker compose -p litellm -f $FILE restart egress"
    fi
    if ! grep -q '^guardrails:' "$DIR/config.yaml" && grep -q '^litellm_settings:' "$DIR/config.yaml"; then
      # The part of this version's config.yaml from the filter's comment to the next section.
      block=$(sed -n '/^# Replaces keys that slipped/,/^litellm_settings:/p' "$SRC/deploy/config.yaml" | sed '$d')
      c=$(mktemp)
      BLOCK="$block" awk '/^litellm_settings:/ && !done { print ENVIRON["BLOCK"] "\n"; done = 1 } { print }' "$DIR/config.yaml" >"$c"
      cat "$c" >"$DIR/config.yaml"
      rm -f "$c"
    else note "config.yaml has guardrails already, or an unusual layout: the key filter was not added."; fi
    mode=$(gateway_mode)
    if [ -n "$mode" ] && ! grep -q '^INTERNAL_GATEWAY_MODE=' "$DIR/.env" 2>/dev/null; then echo "$mode" >>"$DIR/.env"; fi
    go_back() {
      for c in litellm-egress litellm; do docker logs --tail 10 "$c" 2>&1 | sed "s/^/    $c: /" >&2 || true; done
      docker compose -p litellm -f "$FILE" down >/dev/null 2>&1 || true
      cat "$old/compose.yaml" >"$FILE"
      cat "$old/config.yaml" >"$DIR/config.yaml"
      [ "$own_list" = 1 ] || rm -f "$DIR/egress-allow.txt"
      if [ "$FIRST" = 1 ]; then
        { docker compose -p litellm -f "$FILE" up -d --wait db >/dev/null 2>&1 &&
          docker exec litellm-db dropdb -U litellm --force litellm &&
          docker exec litellm-db createdb -U litellm litellm &&
          docker exec -i litellm-db pg_restore -U litellm -d litellm --exit-on-error <"$old/litellm.dump"; } ||
          die "$1 AND the database could not be put back. The old files and database are in $old."
      fi
      docker compose -p litellm -f "$FILE" up -d >/dev/null 2>&1 || die "$1 AND the old setup could not be started again. Its files are in $old."
      rm -rf "$old"
      die "$1 The old setup is back."
    }
    # Networks can't be changed in place, so everything stops once. The data is in volumes, which stay.
    docker compose -p litellm -f "$FILE" down >/dev/null 2>&1 || { rm -rf "$old"; die "the stack could not be stopped. If another stack uses the network \"litellm\", stop that one first. Then: docker compose -p litellm -f $FILE up -d"; }
    cat "$t" >"$FILE"
    rm -f "$t"
    docker compose -p litellm -f "$FILE" up -d >/dev/null 2>&1 || go_back "the new setup could not be started."
    { wait_until_works litellm && wait_until_works egress; } || go_back "LiteLLM did not work behind the proxy."
    if [ -n "$web_now" ] && grep -q '^COMPOSE_PROFILES=.*webui' "$DIR/.env" 2>/dev/null; then wait_until_works webui || go_back "Open WebUI did not work with the new setup."; fi
    if [ "$FIRST" = 1 ]; then
      # The old updater's notes name releases of the other image.
      state=$(conf_get STATE_DIR); state=${state:-/var/lib/litellm-updater}
      for f in "$state/previous" "$state/skip" "$state/pending" "$DIR/start.sh"; do [ ! -e "$f" ] || mv "$f" "$old/"; done
    fi
    ok "LiteLLM works behind the proxy. Allowed hosts: $DIR/egress-allow.txt. The old files are in $old"
  fi
elif [ "$EGRESS" = 1 ]; then ok "the egress proxy is part of the stack"
fi

# ------------------------------------------------- your network, existing stack
if [ "$NEW" = 0 ] && [ -n "$LAN_IP" ]; then
  if [ "$LAN_IP" = none ]; then step "Closing LiteLLM to your network"; else step "Opening LiteLLM to your network"; fi
  port_of=egress
  grep -q '^  egress:' "$FILE" || port_of=litellm
  t=$(mktemp -d)
  cp "$FILE" "$t/compose.old"; cp "$FILE" "$t/compose.yaml"
  cat "$DIR/.env" >"$t/env.old" 2>/dev/null || true
  grep -v '^LITELLM_LAN_IP=' "$t/env.old" >"$t/env" || true
  if [ "$LAN_IP" = none ]; then
    sed -i 's|^\( *\)- \("${LITELLM_LAN_IP:.*\)|\1# - \2|' "$t/compose.yaml"
  else
    echo "LITELLM_LAN_IP=$LAN_IP" >>"$t/env"
    if ! grep -q '^ *\(# \)\{0,1\}- "${LITELLM_LAN_IP:' "$t/compose.yaml"; then
      sed -i 's|^\( *\)- "127\.0\.0\.1:4000:4000".*|&\n\1- "${LITELLM_LAN_IP:?}:4000:4000"|' "$t/compose.yaml"
    fi
    sed -i 's|^\( *\)# - "${LITELLM_LAN_IP:|\1- "${LITELLM_LAN_IP:|' "$t/compose.yaml"
  fi
  docker compose -p litellm --project-directory "$DIR" --env-file "$t/env" -f "$t/compose.yaml" config -q 2>"$t/why" ||
    die "$FILE has an unusual layout ($(tail -1 "$t/why")). Nothing was changed."
  # What the file says in the end counts, also when someone has edited it.
  want=127.0.0.1
  [ "$LAN_IP" = none ] || want=$(printf '%s\n' 127.0.0.1 "$LAN_IP" | sort)
  got=$(open_at "$t/compose.yaml" "$t/env" | sort)
  [ "$got" = "$want" ] || die "$FILE has port lines of its own: port 4000 would be open at $(paste -sd' ' <<<"${got:-no address}"). Nothing was changed. Give the service $port_of only the port lines in $SRC/deploy/stack.yml and run this again."
  lan_back() {
    trap '' INT TERM HUP
    { cat "$t/env.old" >"$DIR/.env" && cat "$t/compose.old" >"$FILE"; } || die "$1 AND the old files could not be put back. They are in $t."
    docker compose -p litellm -f "$FILE" up -d "$port_of" >/dev/null 2>&1 || die "$1 The old settings are back, but could not be started: docker compose -p litellm -f $FILE up -d shows why."
    rm -rf "$t"
    die "$1 The old settings are back."
  }
  [ "$LAN_IP" = none ] || bind_early
  trap 'lan_back "stopped before it was finished."' INT TERM HUP
  # In this order, the two files fit together even if the power fails between them.
  if [ "$LAN_IP" = none ]; then { cat "$t/compose.yaml" >"$FILE" && cat "$t/env" >"$DIR/.env"; } || lan_back "the new settings could not be written."
  else { cat "$t/env" >"$DIR/.env" && cat "$t/compose.yaml" >"$FILE"; } || lan_back "the new settings could not be written."; fi
  docker compose -p litellm -f "$FILE" up -d "$port_of" >/dev/null 2>"$t/why" || lan_back "the port could not be changed ($(tail -1 "$t/why"))."
  wait_until_works "$port_of" 60 && wait_until_works litellm 60 || lan_back "LiteLLM did not work with the new settings."
  if [ "$LAN_IP" != none ]; then
    curl -fsS --noproxy "$LAN_IP" --retry 5 --retry-connrefused -m 10 -o /dev/null "http://$LAN_IP:4000/health/liveliness" 2>/dev/null || lan_back "LiteLLM does not answer at $LAN_IP."
  fi
  trap - INT TERM HUP
  rm -rf "$t"
  [ "$LAN_IP" != none ] || rm -f "$NONLOCAL" # the setting itself goes at the next boot
  if [ "$LAN_IP" = none ]; then ok "only this machine can use LiteLLM now"; else ok "LiteLLM answers at http://$LAN_IP:4000"; fi
fi

# ------------------------------------------------------------------ Open WebUI
if [ "$WEBUI" = 1 ]; then
  step "Adding Open WebUI"
  newest "$WEBUI_IMAGE" webui-
  install -d -m 0500 -o 65532 -g 65532 "$SECRETS/webui"
  put_new() { [ -e "$SECRETS/webui/$1" ] || put_secret "$SECRETS/webui/$1" 65532; }
  openssl rand -hex 32 | put_new WEBUI_SECRET_KEY
  echo admin@localhost | put_new WEBUI_ADMIN_EMAIL
  openssl rand -base64 18 | put_new WEBUI_ADMIN_PASSWORD
  if [ ! -e "$SECRETS/webui/OPENAI_API_KEY" ]; then
    # Made inside LiteLLM's container, so that no key is on a command line. An
    # interrupted run can have left a key of this name, which nobody has.
    docker exec -i -e BUDGET="$WEBUI_BUDGET" litellm python - <<'PY' | put_secret "$SECRETS/webui/OPENAI_API_KEY" 65532 || die "LiteLLM did not make a key for Open WebUI. Run this again with --webui."
import json, os, urllib.error, urllib.request
master = open("/run/secrets/litellm/LITELLM_MASTER_KEY").read().strip()
def post(path, body):
    return json.load(urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:4000" + path, json.dumps(body).encode(),
        {"Authorization": "Bearer " + master, "Content-Type": "application/json"}), timeout=30))
try:
    post("/key/delete", {"key_aliases": ["open-webui"]})
except urllib.error.HTTPError:
    pass  # there is none
print(post("/key/generate", {"key_alias": "open-webui", "key_type": "llm_api",
    "max_budget": float(os.environ["BUDGET"]), "budget_duration": "30d"})["key"])
PY
  fi
  ok "secrets made in $SECRETS/webui; its LiteLLM key may spend $WEBUI_BUDGET USD per 30 days"
  t=$(mktemp)
  sed -E "s#^( *image: $WEBUI_IMAGE)@.*#\\1@$digest#" "$FILE" >"$t"
  origins="http://127.0.0.1:3000;http://localhost:3000"
  if [ -n "$WEBUI_LAN_IP" ]; then
    origins="$origins;http://$WEBUI_LAN_IP:3000"
    lan_line WEBUI_LAN_IP "$t"
  fi
  note "downloading it (about 220 MB)"
  docker pull -q "$WEBUI_IMAGE@$digest" >/dev/null || die "could not download Open WebUI. Run this again with --webui."
  profiles=$(with_profile webui)
  env=$(grep -vE '^(WEBUI_PENDING|WEBUI_LAN_IP|WEBUI_ORIGINS|COMPOSE_PROFILES)=' "$DIR/.env" 2>/dev/null || true)
  cat "$t" >"$FILE"
  rm -f "$t"
  # The profile is what switches it on, so it goes last.
  { printf '%s\n' "$env"; [ -z "$WEBUI_LAN_IP" ] || echo "WEBUI_LAN_IP=$WEBUI_LAN_IP"; echo "WEBUI_ORIGINS=$origins"; echo "COMPOSE_PROFILES=$profiles"; } >"$DIR/.env"
  docker compose -p litellm -f "$FILE" up -d >/dev/null 2>&1 || die "Open WebUI could not be started: docker compose -p litellm -f $FILE up -d shows why."
  wait_until_works webui || { docker logs --tail 20 open-webui 2>&1 | sed 's/^/    /' >&2; die "Open WebUI did not start working within 10 minutes (its last log lines are above)."; }
  ok "Open WebUI works, and reaches LiteLLM with its key"
fi

# -------------------------------------------------------------------- OpenCode
if [ "$OPENCODE" = 1 ] && ! any_key; then
  warn "no provider key was given, so OpenCode is not set up. Run this again with --opencode when you have one."
  OPENCODE=0
fi
if [ "$OPENCODE" = 1 ]; then
  step "Setting up the stack for OpenCode"
  # Reads a config.yaml: which of its own models are in it, and which of
  # OpenCode's models it can serve. Refuses one that could send a private
  # prompt to another provider.
  check_config='
import fnmatch, json, os, sys, yaml
config = yaml.safe_load(sys.stdin)
private = ("deepseek-private", "kimi-private", "glm-private")
entries = config.get("model_list") or []
names = [str(e["model_name"]) for e in entries]
for e in entries:
    if e["model_name"] in private:
        params = e["litellm_params"]
        if not str(params.get("api_base", "")).startswith("http://tinfoil:3301"):
            sys.exit(e["model_name"] + " does not go to the Tinfoil proxy (api_base http://tinfoil:3301/v1)")
        if params.get("fallbacks"):
            sys.exit(e["model_name"] + " has a fallback")
everyday = ("deepseek-everyday", "glm-everyday")
for n in (*everyday, *private):
    if names.count(n) > 1:
        sys.exit(n + " is in it more than once")
for section in ("litellm_settings", "router_settings"):
    settings = config.get(section) or {}
    if settings.get("default_fallbacks"):
        sys.exit("default_fallbacks would send private prompts to another provider when Tinfoil is down")
    for kind in ("fallbacks", "context_window_fallbacks", "content_policy_fallbacks"):
        for rule in settings.get(kind) or []:
            if any(fnmatch.fnmatch(p, str(name)) for name in rule for p in private):
                sys.exit(kind + " would send private prompts to another provider")
    if any(p in (settings.get("model_group_alias") or {}) for p in private):
        sys.exit("model_group_alias gives a private model another target")
wanted = {p: list(v["models"]) for p, v in json.loads(os.environ["TEMPLATE"])["provider"].items()}
print(json.dumps({"present": [n for n in (*everyday, *private) if n in names],
    "usable": {p: [m for m in models if any(m == n or ("*" in n and "/" in n and fnmatch.fnmatch(m, n)) for n in names)] for p, models in wanted.items()}}))
'
  read_config() { docker exec -i -e TEMPLATE="$(jq -c . "$SRC/deploy/opencode/opencode.json")" litellm python -c "$check_config" <"$1" 2>"$t/why"; }

  # Everything is prepared in copies, and checked, before the stack changes.
  t=$(mktemp -d)
  cp "$FILE" "$t/compose.yaml"; cp "$DIR/config.yaml" "$DIR/egress-allow.txt" "$t/"
  cp "$DIR/.env" "$t/env" 2>/dev/null || : >"$t/env"
  cp "$t/env" "$t/env.old"
  if ! grep -q '^  tinfoil:' "$t/compose.yaml"; then
    block=$(sed -n '/^  tinfoil:/,/^  db:/p' "$SRC/deploy/stack.yml" | sed '$d')
    BLOCK="$block" awk '/^  db:/ && !done { print ENVIRON["BLOCK"] "\n"; done = 1 } { print }' "$FILE" >"$t/compose.yaml"
  fi
  # LiteLLM has to reach the Tinfoil proxy directly, not through egress.
  grep -Eq '^ *NO_PROXY:.*tinfoil' "$t/compose.yaml" ||
    sed -i -E 's/^( *NO_PROXY: *)"([^"]*)"/\1"\2,tinfoil"/; t; s/^( *NO_PROXY: *)([^"#]*[^"# ])/\1\2,tinfoil/' "$t/compose.yaml"
  # A stopped Tinfoil proxy should fail a request in seconds (deploy/stack.yml).
  grep -q 'AIOHTTP_TTL_DNS_CACHE' "$t/compose.yaml" || sed -i 's/^\( *\)NO_PROXY:.*/&\n\1AIOHTTP_TTL_DNS_CACHE: "10"/' "$t/compose.yaml"
  grep -q 'sysctls:' "$t/compose.yaml" || sed -i 's/^\( *\)container_name: litellm *$/&\n\1sysctls:\n\1  net.ipv4.tcp_syn_retries: "2"/' "$t/compose.yaml"
  { grep -q '^  tinfoil:' "$t/compose.yaml" && grep -Eq '^ *NO_PROXY:.*,tinfoil' "$t/compose.yaml"; } || die "$FILE has an unusual layout, so the Tinfoil proxy could not be added. Nothing was changed."

  found=$(read_config "$t/config.yaml") || die "$DIR/config.yaml can't be used for this: $(tail -1 "$t/why"). Nothing was changed."
  # Two blocks, because GLM came later. A block that you took out stays out as
  # long as its marker, or one of its models, is there.
  for b in "glm glm-everyday glm-private" "opencode deepseek-everyday deepseek-private kimi-private"; do
    read -r mark wanted <<<"$b"
    if grep -q ">>> $mark" "$t/config.yaml" || jq -e --arg w "$wanted" '.present - (.present - ($w | split(" "))) | length > 0' <<<"$found" >/dev/null; then
      lacks=$(jq -r --arg w "$wanted" '($w | split(" ")) - .present | join(", ")' <<<"$found")
      [ -z "$lacks" ] || warn "$DIR/config.yaml has no $lacks. If you want it, copy its entry from $SRC/deploy/config.yaml and run this again."
      continue
    fi
    block=$(sed -n "/^  # >>> $mark/,/^  # <<< $mark/p" "$SRC/deploy/config.yaml" | sed 's/^  //')
    # As far to the right as the list's first item.
    indent=$(awk '/^model_list:/ { on = 1; next } on && /^ *- / { sub(/-.*/, ""); print; exit } on && /^[^ #]/ { exit }' "$t/config.yaml")
    cp "$t/config.yaml" "$t/config.before"
    BLOCK=$(sed "s/^/$indent/" <<<"$block") awk '{ print } /^model_list: *(#.*)?$/ && !done { print ENVIRON["BLOCK"]; done = 1 }' "$t/config.before" >"$t/config.yaml"
    found=$(read_config "$t/config.yaml") && jq -e --arg w "$wanted" '($w | split(" ")) - .present == []' <<<"$found" >/dev/null ||
      die "DeepInfra and Tinfoil could not be added to the model_list in $DIR/config.yaml. Nothing was changed. Copy them from $SRC/deploy/config.yaml and run this again."
  done
  [ -z "$(tail -c1 "$t/egress-allow.txt")" ] || echo >>"$t/egress-allow.txt"
  for h in api.deepinfra.com '*.tinfoil.sh'; do
    grep -qxF "$h" <<<"$(sed 's/#.*//' "$t/egress-allow.txt" | tr -d ' \t')" || echo "$h" >>"$t/egress-allow.txt"
  done

  tinfoil=0
  if has_key TINFOIL_API_KEY; then
    if grep -Eq "^ *image: $TINFOIL_IMAGE@sha256:[0-9a-f]{64} *\$" "$t/compose.yaml"; then tinfoil=1
    elif [ -z "$(timeout 60 git ls-remote --tags --refs "$REPO_URL" 'tinfoil-v*')" ]; then
      warn "no release of the Tinfoil proxy is published yet, so the private models are left out. Run this again later: $REPO_URL/actions"
    else
      newest "$TINFOIL_IMAGE" tinfoil-
      docker pull -q "$TINFOIL_IMAGE@$digest" >/dev/null || die "could not download the Tinfoil proxy. Nothing was changed."
      sed -i -E "s#^( *image: $TINFOIL_IMAGE)@.*#\1@$digest#" "$t/compose.yaml"
      tinfoil=1
    fi
  fi
  if [ "$tinfoil" = 1 ]; then
    profiles=$(with_profile tinfoil)
    { grep -v '^COMPOSE_PROFILES=' "$t/env.old" || true; echo "COMPOSE_PROFILES=$profiles"; } >"$t/env"
  fi
  docker compose -p litellm --project-directory "$DIR" --env-file "$t/env" -f "$t/compose.yaml" config -q 2>"$t/why" ||
    die "$FILE has an unusual layout, so the Tinfoil proxy could not be added ($(tail -1 "$t/why")). Nothing was changed."

  # The files as they were. If this run is cut short, the next one puts them back.
  install -d -m 0700 "$OLD"
  cp -p "$DIR/config.yaml" "$DIR/egress-allow.txt" "$OLD/"; cp "$t/env.old" "$OLD/env"
  cp -p "$FILE" "$OLD/compose.yaml.new"; sync; mv "$OLD/compose.yaml.new" "$OLD/compose.yaml"
  put_back() {
    trap '' INT TERM HUP
    for c in litellm-egress litellm; do docker logs --tail 10 "$c" 2>&1 | sed "s/^/    $c: /" >&2 || true; done
    { cat "$OLD/compose.yaml" >"$FILE" && cat "$OLD/config.yaml" >"$DIR/config.yaml" && cat "$OLD/egress-allow.txt" >"$DIR/egress-allow.txt" && cat "$OLD/env" >"$DIR/.env"; } ||
      die "$1 AND the old files could not be put back. They are in $OLD."
    # A Tinfoil proxy that the old settings don't have.
    grep -q '^COMPOSE_PROFILES=.*tinfoil' "$DIR/.env" || docker rm -f litellm-tinfoil >/dev/null 2>&1 || true
    { docker compose -p litellm -f "$FILE" up -d --force-recreate egress litellm && docker compose -p litellm -f "$FILE" up -d; } >/dev/null 2>&1 && wait_until_works litellm 60 ||
      die "$1 The old settings are back, but LiteLLM does not work with them either: docker logs litellm shows why."
    rm -rf "$OLD"
    die "$1 The old settings are back, and work. The provider keys are kept."
  }
  trap 'put_back "stopped before it was finished."' INT TERM HUP
  { cat "$t/compose.yaml" >"$FILE" && cat "$t/config.yaml" >"$DIR/config.yaml" && cat "$t/egress-allow.txt" >"$DIR/egress-allow.txt" && cat "$t/env" >"$DIR/.env"; } || put_back "the new settings could not be written."
  note "restarting LiteLLM (about a minute)"
  # Recreated, because neither notices a changed file, and LiteLLM reads its keys at the start.
  { docker compose -p litellm -f "$FILE" up -d --force-recreate egress litellm && docker compose -p litellm -f "$FILE" up -d; } >/dev/null 2>&1 || put_back "the stack could not be started with the new settings."
  { wait_until_works litellm && wait_until_works egress; } || put_back "LiteLLM did not work with the new settings."
  trap - INT TERM HUP
  rm -rf "$t" "$OLD"
  ok "LiteLLM works with the new settings"

  # What OpenCode gets: the models in config.yaml whose provider has a key here.
  models='[]' private='[]'
  while read -r k p; do
    has_key "$k" || continue
    [ "$k" != TINFOIL_API_KEY ] || [ "$tinfoil" = 1 ] || continue
    some=$(jq -c --arg p "$p" '.usable[$p]' <<<"$found")
    [ "$some" != '[]' ] || { warn "$k is there, but $DIR/config.yaml has no entry for OpenCode's models of this provider. Compare $SRC/deploy/config.yaml."; continue; }
    models=$(jq -c --argjson some "$some" '. + $some' <<<"$models")
    [ "$p" != pi-private ] || private=$some
  done <<'LIST'
DEEPINFRA_API_KEY pi-everyday
TINFOIL_API_KEY pi-private
ANTHROPIC_API_KEY pi-anthropic
OPENAI_API_KEY pi-openai
LIST
  [ "$models" != '[]' ] || die "none of the providers with a key can be used yet (see above). Run this again with --opencode after fixing that."
  install -d -m 0700 "$SECRETS/opencode"
  make_key() { # NAME FILE MODELS
    local key
    # Made inside LiteLLM's container, so that no key is on a command line. The
    # present key comes in on stdin; it is kept if LiteLLM still knows it.
    key=$({ cat "$2" 2>/dev/null || true; } | docker exec -i -e NAME="$1" -e MODELS="$3" -e BUDGET="$OPENCODE_BUDGET" litellm python -c '
import json, os, sys, urllib.error, urllib.request
master = open("/run/secrets/litellm/LITELLM_MASTER_KEY").read().strip()
def post(path, body):
    return json.load(urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:4000" + path, json.dumps(body).encode(),
        {"Authorization": "Bearer " + master, "Content-Type": "application/json"}), timeout=30))
key, name, budget = sys.stdin.read().strip(), os.environ["NAME"], os.environ["BUDGET"]
# Only what OpenCode uses: not files, batches or the pass-through to a provider.
settings = {"models": json.loads(os.environ["MODELS"]), "metadata": {"disable_fallbacks": True},
    "allowed_routes": ["/models", "/v1/models", "/v1/chat/completions", "/v1/messages", "/v1/messages/count_tokens", "/v1/responses"]}
if budget:
    settings.update(max_budget=float(budget), budget_duration="30d")
if key:
    try:
        post("/key/update", {"key": key, **settings})
        print(key)
        sys.exit()
    except urllib.error.HTTPError as e:
        if e.code not in (400, 404):
            raise
try:
    post("/key/delete", {"key_aliases": [name]})
except urllib.error.HTTPError:
    pass  # there is none
print(post("/key/generate", {"key_alias": name, "max_budget": 20, "budget_duration": "30d", **settings})["key"])
') && printf '%s' "$key" | put_secret "$2" 0 || die "LiteLLM did not make a key for OpenCode. Run this again with --opencode."
    ok "key in $2, for: $(jq -r 'join(", ")' <<<"$3")"
  }
  make_key opencode "$SECRETS/opencode/LITELLM_KEY" "$models"
  [ "$private" = '[]' ] || make_key opencode-private "$SECRETS/opencode/LITELLM_KEY_PRIVATE" "$private"

  if [ "$tinfoil" = 1 ]; then
    if wait_until_works tinfoil 24; then ok "the Tinfoil proxy works: connected to an enclave that it has verified"
    else
      warn "the Tinfoil proxy has no verified connection, so the private models fail for now. Its last log lines:"
      docker logs --tail 5 litellm-tinfoil 2>&1 | sed 's/^/         /' >&2
    fi
  fi
  note "asking each provider for one short answer (costs less than a cent)"
  # The same kind of request that OpenCode makes.
  docker exec -i -e MODELS="$models" litellm python -c '
import json, os, sys, urllib.error, urllib.request
key, models = sys.stdin.read().strip(), json.loads(os.environ["MODELS"])
ask = [{"role": "user", "content": "Say OK."}]
for name, model, path, body in (
    ("DeepInfra", "deepseek-everyday", "/v1/chat/completions", {"messages": ask, "max_tokens": 64}),
    ("Tinfoil", "deepseek-private", "/v1/chat/completions", {"messages": ask, "max_tokens": 64}),
    ("Anthropic", "anthropic/claude-haiku-5-5", "/v1/messages", {"messages": ask, "max_tokens": 64}),
    ("OpenAI", "openai/gpt-6.2-sol", "/v1/responses", {"input": "Say OK.", "max_output_tokens": 64}),
):
    if model not in models:
        continue
    try:
        urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:4000" + path, json.dumps({"model": model, **body}).encode(),
            {"Authorization": "Bearer " + key, "Content-Type": "application/json", "anthropic-version": "2023-06-01"}), timeout=120).read()
        print("    ok   " + name + " answers (" + model + ")")
    except urllib.error.HTTPError as e:
        text = e.read().decode(errors="replace")
        try:
            text = json.loads(text)["error"]["message"]
        except (ValueError, KeyError, TypeError):
            pass
        print("    !    " + name + " does not answer (" + model + "): " + str(e.code) + " " + " ".join(str(text).split())[:300])
    except OSError as e:
        print("    !    " + name + " does not answer (" + model + "): " + str(e))
' <"$SECRETS/opencode/LITELLM_KEY" || warn "the providers could not be tried"
fi

# ------------------------------------------------------------------- first run
step "Running the updater once"
due=$("$UPDATER" --dry-run 2>&1) || { printf '%s\n' "$due" | sed 's/^/    /' >&2; die "the updater's check failed; its message is above. The timer was not changed."; }
printf '%s\n' "$due" | sed 's/^/    /'
if [ "$(conf_get MODE)" != notify ] && [[ "$due" == *"verified update available"* ]]; then
  if ask "Install it now? (it restarts, and goes back to the current release if the new one does not work)"; then
    "$UPDATER" 2>&1 | sed 's/^/    /' || die "the updater did not finish; its message is above. The timer was not changed."
  else note "not now; the daily timer will install it"; fi
fi

# ----------------------------------------------------------------------- timer
if [ "$TIMER" = 1 ] && [ -d /run/systemd/system ]; then
  step "Daily automatic updates"
  install -m 0644 "$SRC/deploy/pi-updater/litellm-update.service" "$SRC/deploy/pi-updater/litellm-update.timer" "$UNITS/"
  drop=$UNITS/litellm-update.service.d
  # The real path: the folder can be a link to another disk.
  real=$(realpath "$FILE")
  case "$real" in
    /opt/stacks/*) rm -f "$drop/compose-dir.conf" ;;
    *)
      install -d -m 0755 "$drop"
      printf '[Service]\nReadWritePaths="%s"\n' "$(dirname "$real")" >"$drop/compose-dir.conf"
      case "$real" in /home/* | /root/*) printf 'ProtectHome=no\n' >>"$drop/compose-dir.conf" ;; esac
      ;;
  esac
  if [ -n "$UPDATE_TIME" ]; then
    install -d -m 0755 "$UNITS/litellm-update.timer.d"
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* %s\n' "$UPDATE_TIME" >"$UNITS/litellm-update.timer.d/time.conf"
  fi
  systemctl daemon-reload
  systemctl enable litellm-update.timer >/dev/null 2>&1
  systemctl restart litellm-update.timer
  ok "litellm-update.timer is on"
elif [ "$TIMER" = 1 ]; then
  warn "no systemd here, so no timer. Run $UPDATER from another scheduler."
fi
if [ -n "$NOTIFY" ]; then
  if curl -fsS -m 20 -d "litellm-update: installed on $(hostname); updates and failures will be reported here" "$NOTIFY" >/dev/null 2>&1; then ok "test notification sent"
  else warn "could not send a test notification to $NOTIFY"; fi
fi

echo
echo "Done."
lan=$(open_at "$FILE" "$DIR/.env" | grep -vx 127.0.0.1 | head -1 || true)
echo "  API:          http://${lan:-127.0.0.1}:4000$([ -n "$lan" ] || echo "   (this machine only; --lan opens it to your network)")"
echo "  Admin page:   the same address with /ui, user \"admin\", password = the master key:"
echo "                sudo cat $SECRETS/litellm/LITELLM_MASTER_KEY"
if grep -q '^COMPOSE_PROFILES=.*webui' "$DIR/.env" 2>/dev/null; then
  echo "  Chat page:    $(sed -n 's/^WEBUI_ORIGINS=//p' "$DIR/.env" | sed 's/;/  /g')"
  echo "                user \"admin@localhost\", first password:"
  echo "                sudo cat $SECRETS/webui/WEBUI_ADMIN_PASSWORD   (change it after signing in)"
fi
if [ -e "$SECRETS/opencode/LITELLM_KEY" ]; then
  echo "  OpenCode:     on your computer, in a copy of this repository:"
  echo "                bash deploy/opencode/setup.sh${lan:+ http://$lan:4000}"
  echo "                (Windows: deploy\\opencode\\setup.ps1${lan:+ -Url http://$lan:4000})"
  echo "                It asks for this key:"
  echo "                sudo cat $SECRETS/opencode/LITELLM_KEY"
  if [ -e "$SECRETS/opencode/LITELLM_KEY_PRIVATE" ]; then
    echo "                or this one, with which it can use the private models only:"
    echo "                sudo cat $SECRETS/opencode/LITELLM_KEY_PRIVATE"
  fi
fi
if [ -f "$DIR/egress-allow.txt" ]; then
  echo "  Way out:      only to the hosts in $DIR/egress-allow.txt"
fi
echo "  Save now:     copy the files in $SECRETS to your password manager. The backups"
echo "                hold the data, not these."
echo "  Settings:     $CONF (mode $(conf_get MODE), releases install once $(conf_get MIN_RELEASE_AGE_HOURS | grep . || echo 24) h old)"
echo "  Update now:   sudo litellm-update.sh        (--dry-run changes nothing)"
echo "  Results:      journalctl -u litellm-update.service"
