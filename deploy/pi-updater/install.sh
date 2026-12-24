#!/usr/bin/env bash
# Install LiteLLM with verified automatic updates, in one run:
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
#      keys, verifies the pinned release and starts it. A stack that is there
#      already is kept as it is.
#   5. runs the updater once, then enables its daily timer
#
# Safe to run again, to update the installed scripts: it keeps the stack, the
# secrets and the settings that are not given again.
#
# options:
#   --set-key NAME      only store a provider key, such as ANTHROPIC_API_KEY,
#                       and restart LiteLLM. It asks for the key without
#                       showing it (or reads it from a pipe).
#   --dir PATH          folder for the stack (default /opt/stacks/litellm)
#   --lan-ip ADDR       also publish port 4000 on this IPv4 address of the host
#                       (default: this machine only). New stack only.
#   --image NAME        registry path: ghcr.io/berriai/litellm (default) or
#                       docker.io/litellm/litellm. Same images. New stack only.
#   --mode MODE         update (default) or notify: only report a new release
#   --soak-hours N      install a release only once it is N hours old (default 72)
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
UNITS=/etc/systemd/system

DIR=/opt/stacks/litellm YES=0 TIMER=1 IMAGE=ghcr.io/berriai/litellm
LAN_IP="" MODE="" SOAK="" UPDATE_TIME="" NOTIFY="" PING="" SET_KEY=""
args=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --set-key) SET_KEY=${2:?--set-key needs a name such as ANTHROPIC_API_KEY}; shift 2 ;;
    --dir) DIR=${2:?--dir needs a value}; shift 2 ;;
    --lan-ip) LAN_IP=${2:?--lan-ip needs an address}; shift 2 ;;
    --image) IMAGE=${2:?--image needs a value}; shift 2 ;;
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
case "$IMAGE" in ghcr.io/berriai/litellm | docker.io/litellm/litellm) ;; *) die "--image takes ghcr.io/berriai/litellm or docker.io/litellm/litellm" ;; esac
[ -z "$LAN_IP" ] || is_ipv4 "$LAN_IP" || die "--lan-ip takes an IPv4 address"
[ "$LAN_IP" != 0.0.0.0 ] || die "--lan-ip 0.0.0.0 would open LiteLLM on every interface; give the host's LAN address"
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

# LiteLLM runs as UID 65532 and Postgres as UID 70; each can read only its own.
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
  exit 0
fi

case "$(uname -m)" in
  aarch64 | arm64) ARCH=arm64 ;;
  x86_64) ARCH=amd64 ;;
  *) die "unsupported CPU '$(uname -m)'. LiteLLM is built for arm64 and amd64 (a 64-bit OS is needed on a Raspberry Pi)." ;;
esac
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
for f in deploy/stack.yml deploy/config.yaml deploy/start.sh scripts/verify-image.sh deploy/pi-updater/litellm-update.sh \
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
NEW=1
if [ -e "$FILE" ]; then NEW=0; ok "keeping the stack in $DIR"; fi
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
  [ "$free" -ge 6 ] || die "only $free GB free on the disk with $root. The images need about 4.5 GB, and an update keeps two releases."
  ok "$mem MB memory, $free GB free disk"
  for c in litellm litellm-db; do
    ! docker inspect "$c" >/dev/null 2>&1 || die "a container named $c exists, but not from $FILE. Remove or rename it first."
  done
  ! docker volume inspect litellm_db-data >/dev/null 2>&1 ||
    die "the volume litellm_db-data is left from an earlier stack, and new secrets could not open it. Restore that stack's folder $DIR, or delete the volume if you don't need it."
  busy=$(ss -Hlnt 'sport = :4000' 2>/dev/null || true)
  [ -z "$busy" ] || die "port 4000 is already in use (sudo ss -lntp 'sport = :4000' shows by what)."
  if [ -n "$LAN_IP" ]; then
    addrs=$(ip -4 -o addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}')
    grep -qxF "$LAN_IP" <<<"$addrs" || die "$LAN_IP is not an address of this host."
    warn "port 4000 on $LAN_IP is plain HTTP: keys and prompts cross your LAN unencrypted, and every device there can reach the sign-in page."
    ask "Publish on $LAN_IP?" || die "nothing was changed. Run this again without --lan-ip."
  fi
elif [ -n "$LAN_IP" ]; then warn "--lan-ip is ignored: the ports are set in the existing stack."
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
if [ "$NEW" = 0 ]; then
  IMAGE=$(sed -n 's/^ *image: *\(ghcr\.io\/berriai\/litellm\|docker\.io\/litellm\/litellm\)@sha256:.*/\1/p' "$FILE" | head -1)
  [ -n "$IMAGE" ] || die "$FILE does not pin LiteLLM as ghcr.io/berriai/litellm@sha256:<digest> or docker.io/litellm/litellm@sha256:<digest>."
fi
[ "$IMAGE" = ghcr.io/berriai/litellm ] && [ -z "$(conf_get IMAGE)" ] || conf_set IMAGE "$IMAGE"
[ -z "$MODE" ] || conf_set MODE "$MODE"
[ -z "$SOAK" ] || conf_set MIN_RELEASE_AGE_HOURS "$SOAK"
[ -z "$NOTIFY" ] || conf_set NOTIFY_URL "$NOTIFY"
[ -z "$PING" ] || conf_set PING_URL "$PING"
ok "$UPDATER and $LIB/verify-image.sh"

# ------------------------------------------------------------------- new stack
if [ "$NEW" = 1 ]; then
  step "Verifying the pinned release"
  digest=$(sed -n 's|^ *image: ghcr.io/berriai/litellm@\(sha256:[0-9a-f]\{64\}\)$|\1|p' "$SRC/deploy/stack.yml")
  [ -n "$digest" ] || die "deploy/stack.yml does not pin LiteLLM."
  got=$("$LIB/verify-image.sh" "$IMAGE@$digest") || die "the pinned image was not accepted (see above). No container was started."
  ok "LiteLLM $(sed -n 's/^version //p' <<<"$got"): signed by LiteLLM's release workflow on $(date -d "@$(sed -n 's/^signed //p' <<<"$got")" +%F)"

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
    for k in ANTHROPIC_API_KEY OPENAI_API_KEY GEMINI_API_KEY; do ask_key "$k" || true; done
  fi
  install -m 0644 "$SRC/deploy/config.yaml" "$DIR/config.yaml"
  install -m 0644 "$SRC/deploy/start.sh" "$DIR/start.sh"
  { echo COMPOSE_PROJECT_NAME=litellm; [ -z "$LAN_IP" ] || echo "LITELLM_LAN_IP=$LAN_IP"; } >"$DIR/.env"
  t=$(mktemp)
  sed "s|ghcr.io/berriai/litellm@|$IMAGE@|" "$SRC/deploy/stack.yml" >"$t"
  if [ -n "$LAN_IP" ]; then
    # shellcheck disable=SC2016  # the ${...} belongs to compose
    sed -i 's|^\( *\)# - "${LITELLM_LAN_IP:|\1- "${LITELLM_LAN_IP:|' "$t"
    # shellcheck disable=SC2016
    grep -q '^ *- "${LITELLM_LAN_IP:' "$t" || die "deploy/stack.yml has no LAN port line to switch on."
  fi

  step "Starting it (the images are about 1 GB to download)"
  # The compose file goes in place last: until then a new run starts over.
  docker compose -p litellm --project-directory "$DIR" -f "$t" pull -q || die "could not download the images. Run this again."
  install -m 0644 "$t" "$FILE"
  rm -f "$t"
  docker compose -p litellm -f "$FILE" up -d >/dev/null 2>&1 || die "the containers could not be started: docker compose -p litellm -f $FILE up -d shows why."
  note "waiting for it to work (the first start creates the database; allow a few minutes)"
  up=0
  for _ in $(seq 120); do
    if "$UPDATER" --status >/dev/null 2>&1; then up=1; break; fi
    sleep 5
  done
  [ "$up" = 1 ] || { docker logs --tail 20 litellm 2>&1 | sed 's/^/    /' >&2; die "LiteLLM did not start working within 10 minutes (its last log lines are above). After fixing it, run this again."; }
  ok "LiteLLM works: database connected, API answers"
fi

# ------------------------------------------------------------------- first run
step "Running the updater once"
due=$("$UPDATER" --dry-run 2>&1) || { printf '%s\n' "$due" | sed 's/^/    /' >&2; die "the updater's check failed; its message is above. The timer was not changed."; }
printf '%s\n' "$due" | sed 's/^/    /'
if [ "$(conf_get MODE)" != notify ] && [[ "$due" == *"verified update available"* ]]; then
  if ask "Install it now? (LiteLLM restarts; it goes back to the current release if the new one does not work)"; then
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
echo "  API:          http://127.0.0.1:4000${LAN_IP:+ and http://$LAN_IP:4000}"
echo "  Admin page:   the same address with /ui, user \"admin\", password = the master key:"
echo "                sudo cat $SECRETS/litellm/LITELLM_MASTER_KEY"
echo "  Save now:     copy the files in $SECRETS to your password manager. The backups"
echo "                hold the database, not these."
echo "  Settings:     $CONF (mode $(conf_get MODE), releases install once $(conf_get MIN_RELEASE_AGE_HOURS | grep . || echo 72) h old)"
echo "  Update now:   sudo litellm-update.sh        (--dry-run changes nothing)"
echo "  Results:      journalctl -u litellm-update.service"
