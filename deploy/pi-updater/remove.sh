#!/usr/bin/env bash
# Remove the first version of this setup (LiteLLM's own image, without a proxy).
#
#   sudo bash deploy/pi-updater/remove.sh --dry-run    show what it would remove
#   sudo bash deploy/pi-updater/remove.sh
#
# It looks at what is installed first:
#   - the first version still runs: removes its containers, database, secrets,
#     settings, updater, timer and images, so that install.sh can start over
#   - the stack was moved to the hardened image: keeps that, and removes only what
#     the first version left behind
# Before it deletes a stack it saves the database, keys and settings in a folder in /root.
#
# It deletes only what the installer made, by name. It keeps Docker, cosign, curl,
# jq and git, which other stacks use, and files it doesn't know.
#
# options:
#   --dry-run      change nothing
#   --all          remove the stack whichever version it is, Open WebUI included
#   --no-backup    don't save the data first
#   --dir PATH     folder of the stack (default /opt/stacks/litellm)
#   --yes          don't ask
set -euo pipefail

DIR=/opt/stacks/litellm DRY=0 ALL=0 BACKUP=1 YES=0
args=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --all) ALL=1; shift ;;
    --no-backup) BACKUP=0; shift ;;
    --dir) DIR=${2:?--dir needs a value}; shift 2 ;;
    --yes | -y) YES=1; shift ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done
trap 'printf "\nSTOPPED: unexpected error at line %s of remove.sh (command: %s)\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
die() { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }
ok() { printf '    ok   %s\n' "$*"; }
case "$DIR" in *[[:space:]]*) die "--dir must not contain spaces" ;; /?*) DIR=${DIR%/} ;; *) die "--dir must be an absolute path" ;; esac
if [ "$(id -u)" -ne 0 ]; then exec sudo bash "$0" "${args[@]}"; fi
umask 077

FILE=$DIR/compose.yaml
CONF=/etc/litellm-updater.env
UPDATER=/usr/local/sbin/litellm-update.sh
STATE=/var/lib/litellm-updater
UNITS=/etc/systemd/system
FIRST_IMAGE=ghcr.io/berriai/litellm
OWN_IMAGES="ghcr.io/benheise/hardened-litellm ghcr.io/benheise/hardened-open-webui ghcr.io/benheise/hardened-egress ghcr.io/benheise/hardened-tinfoil-proxy"
VOLUMES="litellm_db-data litellm_webui-data"
docker info >/dev/null 2>&1 || die "Docker's service is not running. Start it (sudo systemctl start docker) and run this again."
compose() { docker compose -p litellm -f "$FILE" --profile '*' "$@"; }

# ------------------------------------------------------------ what is installed
[ -f "$FILE" ] || die "there is no $FILE. If the stack is in another folder, give it with --dir. Nothing was changed."
if grep -Eq "^ *image: ghcr.io/benheise/hardened-litellm@" "$FILE"; then
  [ "$ALL" = 1 ] && what=stack || what=leftovers
elif grep -Eq "^ *image: $FIRST_IMAGE@" "$FILE"; then what=stack
else die "$FILE is not a stack that this repository's installer made. Nothing was changed."; fi
! systemctl is-active --quiet litellm-update.service 2>/dev/null || die "the updater is running right now. Run this again when it is done."

images_of() { docker image ls --digests --format '{{.Repository}}@{{.Digest}}' | grep -F "$1@sha256:" | sort -u || true; }
images=$(images_of "$FIRST_IMAGE")
paths=()
add() { local p; for p in "$@"; do if [ -e "$p" ] || [ -L "$p" ]; then paths+=("$p"); fi; done; }

if [ "$what" = leftovers ]; then
  echo "The hardened LiteLLM image runs in $DIR. That stack, its data and its updater stay."
  # The files of the first version are the way back, so the new one has to work.
  [ -x "$UPDATER" ] && "$UPDATER" --status >/dev/null 2>&1 ||
    die "the hardened stack does not work right now (sudo litellm-update.sh --status shows why), so the first version's files are kept. Nothing was changed."
  add "$DIR/before-egress" "$DIR/start.sh" "$DIR/compose.yaml.first-version" "$CONF.first-version"
  if [ "${#paths[@]}" = 0 ] && [ -z "$images" ]; then echo "Nothing is left of the first version."; exit 0; fi
else
  mine=$(compose ps -aq) || die "docker compose cannot read $FILE. Nothing was changed."
  # A stack of yours can have joined one of its networks.
  others=""
  for net in $(docker network ls -q --filter label=com.docker.compose.project=litellm); do
    for c in $(docker network inspect -f '{{range $id, $c := .Containers}}{{$id}} {{end}}' "$net" 2>/dev/null || true); do
      grep -qF "$c" <<<"$(docker ps -q --no-trunc --filter label=com.docker.compose.project=litellm)" ||
        others="$others $(docker inspect -f '{{.Name}}' "$c" | tr -d /)"
    done
  done
  [ -z "$others" ] || die "containers of another stack use this stack's network:$others. Stop them or take them off it first. Nothing was changed."
  if [ "$ALL" = 1 ]; then for i in $OWN_IMAGES; do images=$(printf '%s\n%s' "$images" "$(images_of "$i")"); done; fi
  # The Postgres image goes too, unless another container uses it: Docker refuses then.
  images=$(printf '%s\n%s' "$images" "$(sed -n 's/^ *image: \(postgres@sha256:[0-9a-f]\{64\}\) *$/\1/p' "$FILE")" | sed '/^$/d')
  add "$DIR/compose.yaml.first-version" "$DIR/compose.yaml.previous" "$DIR/.env" "$DIR/config.yaml" "$DIR/start.sh" \
    "$DIR/egress-allow.txt" "$DIR/secrets" "$DIR/before-egress" "$DIR/before-opencode" /etc/sysctl.d/90-litellm-lan.conf "$CONF" "$CONF.first-version" "$UPDATER" /usr/local/lib/litellm "$STATE" \
    "$UNITS/litellm-update.service" "$UNITS/litellm-update.timer" "$UNITS/litellm-update.service.d" "$UNITS/litellm-update.timer.d"
  add "$FILE" # last, so that a run that was cut short can be repeated
fi

echo
echo "This will be removed:"
if [ "$what" = stack ]; then
  for c in $mine; do docker inspect -f '  container  {{.Name}}' "$c" | tr -d /; done
  for v in $VOLUMES; do if docker volume inspect "$v" >/dev/null 2>&1; then echo "  data       $v"; fi; done
fi
for p in "${paths[@]}"; do echo "  file       $p"; done
while IFS= read -r i; do [ -z "$i" ] || echo "  image      ${i:0:70}"; done <<<"$images"
echo
if [ "$DRY" = 1 ]; then echo "Dry run: nothing was changed."; exit 0; fi
if [ "$what" = stack ]; then
  if [ "$BACKUP" = 1 ]; then echo "The database, keys and settings are saved in a folder in /root first."
  else echo "NO BACKUP: virtual keys, budgets, spend, provider keys and chats are gone for good."; fi
fi
if [ "$YES" = 0 ]; then
  { : </dev/tty; } 2>/dev/null || die "this needs an answer and there is no terminal. Nothing was changed."
  printf 'Type "remove" to continue: ' >/dev/tty
  read -r a </dev/tty || a=""
  [ "$a" = remove ] || die "nothing was changed."
fi

# ----------------------------------------------------------------------- remove
if [ "$what" = stack ]; then
  timer=0
  if systemctl is-enabled --quiet litellm-update.timer 2>/dev/null; then timer=1; systemctl stop litellm-update.timer; fi
  if [ "$BACKUP" = 1 ]; then
    to=/root/litellm-removed-$(date +%Y%m%d-%H%M%S)
    not_saved() {
      rm -rf "$to"
      [ "$timer" = 0 ] || systemctl start litellm-update.timer || true
      die "$1 Nothing was removed. If you don't need the data, run this again with --no-backup."
    }
    mkdir "$to"
    if docker volume inspect litellm_db-data >/dev/null 2>&1; then
      compose up -d --wait db >/dev/null 2>&1 || not_saved "the database could not be started (docker logs litellm-db shows why)."
      docker exec litellm-db pg_dump -U litellm -Fc litellm >"$to/litellm.dump" || not_saved "the database could not be saved."
      docker exec -i litellm-db pg_restore -l <"$to/litellm.dump" >/dev/null || not_saved "the saved database is not readable."
    fi
    if docker volume inspect litellm_webui-data >/dev/null 2>&1; then
      compose stop open-webui >/dev/null 2>&1 || not_saved "Open WebUI could not be stopped."
      pg=$(sed -n 's/^ *image: \(postgres@sha256:[0-9a-f]\{64\}\) *$/\1/p' "$FILE" | head -1)
      docker run --rm --network none -v litellm_webui-data:/data:ro --entrypoint tar "$pg" -C /data -czf - . >"$to/open-webui.tar.gz" ||
        not_saved "Open WebUI's data could not be saved."
    fi
    keep=()
    for p in "$FILE" "$DIR/.env" "$DIR/config.yaml" "$DIR/start.sh" "$DIR/egress-allow.txt" "$DIR/secrets" "$CONF"; do if [ -e "$p" ]; then keep+=("${p#/}"); fi; done
    tar -C / -czf "$to/settings-and-keys.tar.gz" "${keep[@]}" || not_saved "the settings could not be saved."
    ok "saved in $to"
  fi
  compose down >/dev/null 2>&1 || die "the containers could not be removed: docker compose -p litellm -f $FILE down shows why. The data is still there."
  for v in $VOLUMES; do if docker volume inspect "$v" >/dev/null 2>&1; then docker volume rm "$v" >/dev/null || die "the volume $v could not be removed."; fi; done
  ok "containers, networks and data removed"
  if [ "$timer" = 1 ]; then systemctl disable litellm-update.timer >/dev/null 2>&1 || true; fi
fi
if [ "${#paths[@]}" -gt 0 ]; then
  rm -rf -- "${paths[@]}"
  ok "files removed"
fi
if [ "$what" = stack ]; then
  if [ -d /run/systemd/system ]; then systemctl daemon-reload; systemctl reset-failed litellm-update.service 2>/dev/null || true; fi
  if rmdir "$DIR" 2>/dev/null; then ok "$DIR removed"
  else echo "    !    $DIR stays: it holds files that the installer didn't make: $(ls -A "$DIR" | tr '\n' ' ')"; fi
fi
while IFS= read -r i; do
  [ -n "$i" ] || continue
  if docker image rm "$i" >/dev/null 2>&1; then ok "image ${i%@*} removed"
  else echo "    !    image ${i%@*} stays: another container uses it"; fi
done <<<"$images"

echo
echo "Done."
if [ "$what" = stack ]; then
  if [ "$BACKUP" = 1 ]; then
    echo "  Saved:      $to   (holds your keys; delete it once you don't need it)"
  fi
  echo "  Start over: sudo bash deploy/pi-updater/install.sh"
else echo "  The hardened stack was not touched: sudo litellm-update.sh --status"; fi
