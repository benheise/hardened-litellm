#!/usr/bin/env bash
# Keep a LiteLLM deployment, with its egress proxy, Tinfoil proxy and Open WebUI,
# on the newest *verified* releases.
#
#   litellm-update.sh                    check, verify, and update (or notify, see MODE)
#   litellm-update.sh --dry-run          check and verify only; change nothing
#   litellm-update.sh --status           show what runs, and test that it works
#   litellm-update.sh --backup           save the data now
#   litellm-update.sh --rollback [--yes] go back to the release before the last
#                                        update, with the data saved then
#   litellm-update.sh --update-postgres  move Postgres to the newest build of POSTGRES_TAG
#
# The first four do the egress proxy, LiteLLM, the Tinfoil proxy, and then Open
# WebUI, as far as the stack runs them. Each is updated, and rolled back, on its
# own. --egress, --litellm, --tinfoil or --webui before the action picks one;
# --rollback means LiteLLM without it.
#
# deploy/pi-updater/install.sh installs this script, its settings and a daily
# timer.
#
# Each run:
#   1. lists the releases (vX.Y.Z-hN; webui-, egress- or tinfoil- in front for
#      those: the version, then this repository's build number) newer than the running one. A newer
#      version number is the only way forward, so a tag that was moved back
#      changes nothing;
#   2. takes the newest one that passes scripts/verify-image.sh (signature by
#      this repository's build workflow on main, right release for its tag)
#      and whose signature is at least MIN_RELEASE_AGE_HOURS old. One still
#      too young is passed over for the one before it. The build has already
#      waited 72 hours after upstream's own release (ci/plan.sh). A release that
#      fails verification stops the run;
#   3. MODE=update: checks that the running release works, pulls the image,
#      saves its data, rewrites the digest in the compose file, redeploys,
#      and tests the new release: right image, database connected, and an
#      authenticated API request. If that fails, the old release AND the saved
#      data are put back, because a new release may have changed the
#      database in ways the old one can't use. A failed release is not tried
#      again on this host. A run cut short after the switch (power loss,
#      reboot) is finished by the next run.
#      MODE=notify: only reports.
# It also reports when the running release is older than STALE_DAYS, and when
# a newer Postgres build exists.
#
# Settings: /etc/litellm-updater.env (root:root, 0600), see the example file.
# The script reads it itself; a variable set in the environment wins.
#
# State, in STATE_DIR (webui/, egress/ and tinfoil/ in it for those): previous, skip, pending, told-* and backups/. Remove a
# line from skip to try a failed release again.
#
# Needs: bash, curl, jq, git, flock, docker (buildx, compose), cosign 3.x.
set -euo pipefail
umask 077

action=run yes=0 part=""
for arg in "$@"; do
  case "$arg" in
    --egress | --litellm | --tinfoil | --webui) part=${arg#--} ;;
    --dry-run | --status | --backup | --rollback | --update-postgres) action=${arg#--} ;;
    --yes) yes=1 ;;
    *) echo "usage: litellm-update.sh [--egress|--litellm|--tinfoil|--webui] [--dry-run|--status|--backup|--rollback [--yes]|--update-postgres]" >&2; exit 2 ;;
  esac
done

# KEY=VALUE lines, read as data (never executed). The last line for a key
# counts, and the environment wins over the file.
declare -A from_file=()
CONFIG=${CONFIG:-/etc/litellm-updater.env}
if [[ -r "$CONFIG" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*([A-Z_]+)=(.*)$ ]] || continue
    key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    val=${val%"${val##*[![:space:]]}"}
    if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then val=${BASH_REMATCH[1]}; fi
    case $key in
      COMPOSE_FILE | COMPOSE_PROJECT | CONTAINER | DB_CONTAINER | IMAGE | WEBUI_CONTAINER | WEBUI_IMAGE | EGRESS_CONTAINER | EGRESS_IMAGE | TINFOIL_CONTAINER | TINFOIL_IMAGE | POSTGRES_TAG | RELEASES_URL | MODE | VERIFY_SCRIPT | \
        STATE_DIR | STALE_DAYS | MIN_RELEASE_AGE_HOURS | MIN_FREE_GB | KEEP_BACKUPS | HEALTH_TIMEOUT | NOTIFY_URL | PING_URL)
        [[ -z "${!key+set}" || -n "${from_file[$key]:-}" ]] || continue
        from_file[$key]=1
        printf -v "$key" '%s' "$val" ;;
      *) echo "litellm-update: ignoring unknown setting $key in $CONFIG" >&2 ;;
    esac
  done < "$CONFIG"
fi

COMPOSE_FILE=${COMPOSE_FILE:-/opt/stacks/litellm/compose.yaml}
COMPOSE_PROJECT=${COMPOSE_PROJECT:-litellm}
CONTAINER=${CONTAINER:-litellm}
DB_CONTAINER=${DB_CONTAINER:-litellm-db}
IMAGE=${IMAGE:-ghcr.io/benheise/hardened-litellm}
WEBUI_CONTAINER=${WEBUI_CONTAINER:-open-webui}
WEBUI_IMAGE=${WEBUI_IMAGE:-ghcr.io/benheise/hardened-open-webui}
EGRESS_CONTAINER=${EGRESS_CONTAINER:-litellm-egress}
EGRESS_IMAGE=${EGRESS_IMAGE:-ghcr.io/benheise/hardened-egress}
TINFOIL_CONTAINER=${TINFOIL_CONTAINER:-litellm-tinfoil}
TINFOIL_IMAGE=${TINFOIL_IMAGE:-ghcr.io/benheise/hardened-tinfoil-proxy}
POSTGRES_TAG=${POSTGRES_TAG:-17-alpine}
RELEASES_URL=${RELEASES_URL:-https://github.com/benheise/hardened-litellm}
MODE=${MODE:-update}
VERIFY_SCRIPT=${VERIFY_SCRIPT:-/usr/local/lib/litellm/verify-image.sh}
STATE_DIR=${STATE_DIR:-/var/lib/litellm-updater}
STALE_DAYS=${STALE_DAYS:-21}
MIN_RELEASE_AGE_HOURS=${MIN_RELEASE_AGE_HOURS:-24}
MIN_FREE_GB=${MIN_FREE_GB:-4}
KEEP_BACKUPS=${KEEP_BACKUPS:-7}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-900}

log() { echo "litellm-update: $*"; }
notify() {
  log "$*"
  if [[ -n "${NOTIFY_URL:-}" ]]; then
    curl -fsS --max-time 20 -d "litellm-update: $*" "$NOTIFY_URL" >/dev/null || log "notification failed"
  fi
}
die() { trap - ERR; notify "ERROR: $*"; exit 1; }
ping_url() { # [/fail]
  [[ -n "${PING_URL:-}" ]] || return 0
  curl -fsS --max-time 20 --retry 2 -o /dev/null "${PING_URL%/}${1:-}" 2>/dev/null || log "could not reach PING_URL"
}
bad_setting() { ping_url /fail; die "$*"; }
for n in STALE_DAYS MIN_RELEASE_AGE_HOURS MIN_FREE_GB KEEP_BACKUPS HEALTH_TIMEOUT; do
  [[ "${!n}" =~ ^(0|[1-9][0-9]{0,5})$ ]] || bad_setting "$n must be a whole number"
done
(( HEALTH_TIMEOUT > 0 && KEEP_BACKUPS > 0 )) || bad_setting "HEALTH_TIMEOUT and KEEP_BACKUPS must be at least 1"
[[ "$MODE" == update || "$MODE" == notify ]] || bad_setting "unknown MODE $MODE (update or notify)"
[[ -f "$COMPOSE_FILE" ]] || bad_setting "no compose file at $COMPOSE_FILE"

compose() { docker compose --progress quiet -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "$@"; }

# All parts: one after the other, so that trouble with one doesn't hold back
# the others. One ping for all.
if [[ -z "$part" ]]; then
  part=litellm
  if [[ "$action" =~ ^(run|dry-run|status|backup)$ ]]; then
    services=$(compose config --services) || bad_setting "docker compose cannot read $COMPOSE_FILE"
    parts=()
    if grep -qx egress <<<"$services"; then parts+=(egress); fi
    parts+=(litellm)
    if grep -qx tinfoil <<<"$services"; then parts+=(tinfoil); fi
    if grep -qx open-webui <<<"$services"; then parts+=(webui); fi
    if (( ${#parts[@]} > 1 )); then
      flags=() rc=0
      [[ "$action" == run ]] || flags=("--$action")
      [[ "$action" != run ]] || trap 'ping_url /fail; exit 1' TERM INT
      for p in "${parts[@]}"; do
        [[ ! "$p $action" =~ ^(egress|tinfoil)\ backup$ ]] || continue
        PING_URL='' "$0" "--$p" "${flags[@]}" || rc=1
      done
      if [[ "$action" == run ]]; then if (( rc == 0 )); then ping_url; else ping_url /fail; fi; fi
      exit "$rc"
    fi
  fi
fi
[[ "$part $action" != "webui update-postgres" ]] || bad_setting "Open WebUI has no Postgres"
[[ ! "$part $action" =~ ^(egress|tinfoil)\ (update-postgres|backup)$ ]] || bad_setting "the $part proxy has no data"
lock=$STATE_DIR/lock service=litellm name=LiteLLM ext=dump tag_prefix=""
if [[ "$part" == webui ]]; then
  IMAGE=$WEBUI_IMAGE CONTAINER=$WEBUI_CONTAINER STATE_DIR=$STATE_DIR/webui
  service=open-webui name="Open WebUI" ext=tar.gz tag_prefix=webui-
fi
# Where the check of a release runs: LiteLLM is the proxy's client, and the
# proxy's own image has nothing to run a check with.
probe_in=$CONTAINER
if [[ "$part" == egress ]]; then
  IMAGE=$EGRESS_IMAGE CONTAINER=$EGRESS_CONTAINER STATE_DIR=$STATE_DIR/egress
  service=egress name="the egress proxy" tag_prefix=egress-
fi
if [[ "$part" == tinfoil ]]; then
  IMAGE=$TINFOIL_IMAGE CONTAINER=$TINFOIL_CONTAINER STATE_DIR=$STATE_DIR/tinfoil
  service=tinfoil name="the Tinfoil proxy" tag_prefix=tinfoil-
fi
has_data=1
if [[ "$part" == egress || "$part" == tinfoil ]]; then has_data=0; fi

backups=$STATE_DIR/backups
previous=$STATE_DIR/previous # "<digest> <backup>": the release before the last update, and the data saved then
skip=$STATE_DIR/skip         # "<digest> <version>" lines: releases that failed here
pending=$STATE_DIR/pending   # "<egress|litellm|tinfoil|webui|postgres> <new digest> <old digest> <backup> [failed]" while a switch is unfinished

# --------------------------------------------------------------- the deployment
repo_of() { if [[ "$1" == postgres ]]; then echo postgres; else echo "$IMAGE"; fi; }
container_of() { if [[ "$1" == postgres ]]; then echo "$DB_CONTAINER"; else echo "$CONTAINER"; fi; }
running_image() { docker inspect "$1" --format '{{.Config.Image}}' 2>/dev/null || true; }
pinned() { # KIND [FILE]: the digest the compose file pins; fails unless there is exactly one
  local refs repo
  repo=$(repo_of "$1")
  mapfile -t refs < <(sed -n "s|^[[:space:]]*image:[[:space:]]*${repo//./\\.}@\(sha256:[0-9a-f]\{64\}\)[[:space:]]*\$|\1|p" "${2:-$COMPOSE_FILE}")
  [[ ${#refs[@]} -eq 1 ]] || return 1
  echo "${refs[0]}"
}
switch() { # KIND FROM TO: put the TO digest in the compose file and redeploy
  # Every step is chained: callers test the result, which turns set -e off in
  # here. Written in place, so the file keeps its owner and mode. The saved
  # copy is complete before the original changes: a failed write puts it back,
  # and the next run does after a power loss.
  local repo text
  repo=$(repo_of "$1")
  text=$(cat "$COMPOSE_FILE") || return 1
  cp -p "$COMPOSE_FILE" "$COMPOSE_FILE.previous.tmp" && sync "$COMPOSE_FILE.previous.tmp" \
    && mv "$COMPOSE_FILE.previous.tmp" "$COMPOSE_FILE.previous" || return 1
  if ! { printf '%s\n' "${text//"$repo@$2"/"$repo@$3"}" > "$COMPOSE_FILE" && sync "$COMPOSE_FILE"; }; then
    cat "$COMPOSE_FILE.previous" > "$COMPOSE_FILE"
    return 1
  fi
  compose up -d >/dev/null
}
# Healthy is not enough: this also makes a request the way a client does. The
# key is read inside the container, so it is never on a command line here.
probe='
import json, urllib.request
base = "http://127.0.0.1:4000"
ready = json.load(urllib.request.urlopen(base + "/health/readiness", timeout=10))
assert ready.get("db") == "connected", ready
key = open("/run/secrets/litellm/LITELLM_MASTER_KEY").read().strip()
req = urllib.request.Request(base + "/v1/models", headers={"Authorization": "Bearer " + key})
assert isinstance(json.load(urllib.request.urlopen(req, timeout=20))["data"], list)
'
if [[ "$part" == webui ]]; then
  # Its key must work too: without LiteLLM it is an empty page.
  probe='
import json, os, urllib.request
assert json.load(urllib.request.urlopen("http://127.0.0.1:8080/ready", timeout=10))["status"] is True
key = open("/run/secrets/webui/OPENAI_API_KEY").read().strip()
req = urllib.request.Request(os.environ["OPENAI_API_BASE_URL"] + "/models", headers={"Authorization": "Bearer " + key})
assert isinstance(json.load(urllib.request.urlopen(req, timeout=20))["data"], list)
'
fi
if [[ "$part" == egress ]]; then
  # In: LiteLLM answers through it. Out: it refuses a host that isn't listed.
  # Nothing here needs the internet, so an outage doesn't count as a failure.
  probe='
import http.client
litellm = http.client.HTTPConnection("egress", 4000, timeout=20)
litellm.request("GET", "/health/liveliness")
assert litellm.getresponse().status == 200
proxy = http.client.HTTPConnection("egress", 3128, timeout=10)
proxy.request("CONNECT", "not-listed.invalid:443")
assert proxy.getresponse().status == 403
'
fi
if [[ "$part" == tinfoil ]]; then
  # 200 only while it holds a connection to an enclave that it has verified. So
  # this needs Tinfoil to be up. If it isn't, the update is not started, or the
  # old release fails the same check and the new one isn't blamed for it.
  probe='
import http.client
tinfoil = http.client.HTTPConnection("tinfoil", 3301, timeout=20)
tinfoil.request("GET", "/healthz")
assert tinfoil.getresponse().status == 200
'
fi
works() { timeout 60 docker exec "$probe_in" python -c "$probe" >/dev/null 2>&1; }
works_within() { # SECONDS [KIND DIGEST]: it works, and KIND runs DIGEST; at least one try
  local deadline=$((SECONDS + $1))
  while :; do
    if [[ -z "${2:-}" || "$(running_image "$(container_of "$2")")" == "$(repo_of "$2")@$3" ]] && works; then return 0; fi
    (( SECONDS < deadline )) || return 1
    sleep 5
  done
}
version_of() { # DIGEST: the release an image was built as
  local v
  v=$(docker image inspect "$IMAGE@$1" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | sed -n 's/^HARDENED_VERSION=//p')
  echo "${v:-unknown}"
}

# --------------------------------------------------------------------- the data
db_exec() { docker exec -i "$DB_CONTAINER" "$@"; }
db_ready() { # start it if needed
  local i
  compose up -d db >/dev/null || return 1
  for (( i = 0; i < 60; i++ )); do
    if db_exec pg_isready -q -h 127.0.0.1 -U litellm -d postgres </dev/null; then return 0; fi
    sleep 2
  done
  return 1
}
webui_data() { # IMAGE ACTION: webui/data.py on the volume of a stopped Open WebUI
  local volume
  volume=$(docker volume ls -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" --filter label=com.docker.compose.volume=webui-data)
  [[ -n "$volume" && "$volume" != *$'\n'* ]] || return 1
  docker run --rm -i --network none --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges \
    -v "$volume:/app/backend/data" --entrypoint python "$1" /app/data.py "$2"
}
backup() { # LABEL [IMAGE]: prints the file name. IMAGE: Open WebUI is stopped; use this image to read its data
  local f
  if (( ! has_data )); then echo -; return; fi # nothing to save
  f=$backups/$1-$(date -u +%Y%m%dT%H%M%SZ).$ext
  install -d -m 0700 "$backups" || return 1
  if [[ "$part" == webui ]]; then
    if if [[ -n "${2:-}" ]]; then webui_data "$2" backup </dev/null; else docker exec "$CONTAINER" python /app/data.py backup; fi > "$f.part" \
      && docker run --rm -i --network none --entrypoint python "${2:-$IMAGE@$(pinned webui)}" /app/data.py check < "$f.part"; then
      mv "$f.part" "$f" && sync "$f" && echo "$f"
      return
    fi
    rm -f "$f.part"
    return 1
  fi
  # pg_restore --list reads the dump back, so a cut-off file is noticed now.
  if db_exec pg_dump -U litellm -Fc litellm </dev/null > "$f.part" && [[ -s "$f.part" ]] \
    && db_exec pg_restore --list < "$f.part" >/dev/null; then
    mv "$f.part" "$f" && sync "$f" && echo "$f"
  else
    rm -f "$f.part"
    return 1
  fi
}
prune_backups() { # keep the newest ones, and always the one --rollback needs
  local keep=""
  (( has_data )) || return 0
  [[ ! -s "$previous" ]] || read -r _ keep < "$previous"
  find "$backups" -maxdepth 1 -name "*.$ext" -printf '%T@ %p\n' 2>/dev/null | sort -rn | tail -n +$((KEEP_BACKUPS + 1)) \
    | cut -d' ' -f2- | while IFS= read -r f; do [[ "$f" == "$keep" ]] || rm -f "$f"; done
}
restore() { # FILE DIGEST: replace the data; what is there now is saved first. DIGEST is the release that made FILE
  (( has_data )) || return 0
  [[ -s "$1" ]] || return 1
  compose stop "$service" >/dev/null || return 1
  if [[ "$part" == webui ]]; then
    backup before-restore "$IMAGE@$2" >/dev/null || log "could not save the data as it was before the restore"
    webui_data "$IMAGE@$2" restore < "$1"
    return
  fi
  db_ready || return 1
  backup before-restore >/dev/null || log "could not save the database as it was before the restore"
  db_exec dropdb -U litellm --force --if-exists litellm </dev/null \
    && db_exec createdb -U litellm litellm </dev/null \
    && db_exec pg_restore -U litellm -d litellm --exit-on-error < "$1"
}

# ------------------------------------------------------------------ after a switch
settle() { # KIND NEW OLD BACKUP: check what was just deployed, and go back if it does not work
  local older="" repo
  repo=$(repo_of "$1")
  works_within "$HEALTH_TIMEOUT" "$1" "$2" || roll_back "$1" "$2" "$3" "$4" "did not work within ${HEALTH_TIMEOUT}s"
  if [[ "$1" != postgres ]]; then
    # Keep the image just left for --rollback, and remove the one before it.
    [[ ! -s "$previous" ]] || read -r older _ < "$previous"
    echo "$3 $4" > "$previous"
  fi
  rm -f "$pending"
  if [[ -n "$older" && "$older" != "$2" && "$older" != "$3" ]]; then docker image rm "$repo@$older" >/dev/null 2>&1 || true; fi
  prune_backups
  if [[ "$1" != postgres ]]; then notify "updated $name to $(version_of "$2") (was $(version_of "$3")); $repo@$2"
  else notify "updated Postgres to $repo@$2 (was $3)"; fi
}
roll_back() { # KIND NEW OLD BACKUP REASON; never returns
  local what logs
  if [[ "$1" != postgres ]]; then what="$name $(version_of "$2")"; else what="Postgres $2"; fi
  log "$what $5; going back to $3"
  logs=$STATE_DIR/failed-$(date -u +%Y%m%dT%H%M%SZ).log
  docker logs --tail 200 "$(container_of "$1")" > "$logs" 2>&1 || true
  # Until the old image is back the marker stays, so a run cut short here is
  # picked up again, and it says that the new image already failed.
  echo "$1 $2 $3 $4 failed" > "$pending"
  # A Postgres build of the same major version reads the same files, so only
  # the other updates need their data back.
  if [[ "$1" != postgres ]]; then
    restore "$4" "$3" || die "$what $5 AND its data could not be restored from $4; $name is stopped. Look at it now (README, \"Restoring by hand\")"
  fi
  switch "$1" "$2" "$3" || die "$what $5 AND going back to $3 failed; look at the deployment now"
  if works_within "$HEALTH_TIMEOUT" "$1" "$3"; then
    echo "$2 $what" >> "$skip"
    rm -f "$pending"
    die "$what $5; went back to $3, which works. It will not be tried again on this host. Its last log lines are in $logs"
  fi
  rm -f "$pending"
  die "$what $5; went back to $3, which does not work either. That points at this host or the settings, not the release. Log: $logs"
}
deploy() { # KIND NEW OLD LABEL: save the data, switch, check
  local file
  file=$(backup "$4") || die "could not save the data; nothing was changed"
  [[ "$file" == - ]] || log "data saved to $file"
  echo "$1 $2 $3 $file" > "$pending"
  sync "$pending"
  switch "$1" "$3" "$2" || roll_back "$1" "$2" "$3" "$file" "could not be deployed"
  settle "$1" "$2" "$3" "$file"
}
enough_space() {
  local root free
  root=$(docker info --format '{{.DockerRootDir}}')
  free=$(df -Pk "$root" | awk 'NR == 2 {print int($4 / 1048576)}')
  (( free >= MIN_FREE_GB )) || die "only $free GB free on the disk with $root; an update needs $MIN_FREE_GB (MIN_FREE_GB). Nothing was changed"
}

# ------------------------------------------------------------------------- status
if [[ "$action" == status ]]; then
  have=$(pinned "$part") || { log "expected exactly one $IMAGE@sha256:<digest> in $COMPOSE_FILE"; exit 1; }
  log "$name $(version_of "$have"), $IMAGE@$have"
  [[ "$part" != litellm ]] || log "Postgres $(docker exec "$DB_CONTAINER" postgres --version 2>/dev/null | awk '{print $3}' | grep . || echo 'not running')"
  [[ ! -s "$pending" ]] || log "an update was cut short; the next run finishes it"
  if [[ -s "$previous" ]]; then read -r p _ < "$previous"; log "--rollback goes back to $(version_of "$p")"; fi
  (( ! has_data )) || log "newest backup: $(find "$backups" -maxdepth 1 -name "*.$ext" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2- | grep . || echo none)"
  if works; then
    if [[ "$part" == egress ]]; then log "it works: passes requests to LiteLLM, refuses hosts that aren't listed"
    elif [[ "$part" == tinfoil ]]; then log "it works: connected to a Tinfoil enclave that it has verified"
    else log "it works: database connected, API answers"; fi
    exit 0
  fi
  log "it does NOT work; see: docker logs $CONTAINER"
  exit 1
fi

# -------------------------------------------------------------------------- start
install -d -m 0700 "${lock%/*}" "$STATE_DIR"
# One run at a time: the timer and a run by hand must not both redeploy.
exec 9>"$lock"
flock -n 9 || { log "another run is in progress; nothing done"; exit 0; }
# Anything that fails without its own message must still be reported.
trap 'notify "ERROR: unexpected failure at line $LINENO; nothing more was done"' ERR
trap 'die "stopped before it finished (a timeout or a shutdown); the next run picks it up"' TERM INT
# shellcheck disable=SC2329  # called by the EXIT trap
on_exit() {
  local rc=$?
  trap - ERR
  [[ "$action" == run ]] || return 0
  if (( rc == 0 )); then ping_url; else ping_url /fail; fi
}
trap on_exit EXIT
# Send a standing message once per VALUE, so a daily timer doesn't repeat it.
notify_once() { # KEY VALUE MESSAGE
  if [[ "$(cat "$STATE_DIR/told-$1" 2>/dev/null)" == "$2" ]]; then log "$3"; return 0; fi
  notify "$3"
  echo "$2" > "$STATE_DIR/told-$1"
}

if [[ "$action" == backup ]]; then
  file=$(backup manual) || die "could not save the data"
  prune_backups
  log "data saved to $file"
  exit 0
fi

# A switch that never got its checks: finish it before anything new.
if [[ -s "$pending" && "$action" != dry-run ]]; then
  read -r p_kind p_new p_old p_file p_failed < "$pending" || true
  [[ "$p_kind $p_new $p_old" =~ ^($part|postgres)\ sha256:[0-9a-f]{64}\ sha256:[0-9a-f]{64}$ ]] || die "corrupt state file $pending"
  if ! now=$(pinned "$p_kind"); then
    # Power was lost while the file was being written: take the saved copy.
    [[ -f "$COMPOSE_FILE.previous" ]] && now=$(pinned "$p_kind" "$COMPOSE_FILE.previous") \
      && [[ "$now" == "$p_new" || "$now" == "$p_old" ]] || die "the last update was cut short and $COMPOSE_FILE is damaged; restore it by hand"
    log "the compose file was damaged by the interruption; restoring the saved copy"
    cat "$COMPOSE_FILE.previous" > "$COMPOSE_FILE"
  fi
  if [[ -n "$p_failed" && ( "$now" == "$p_new" || "$now" == "$p_old" ) ]]; then
    roll_back "$p_kind" "$p_new" "$p_old" "$p_file" "failed before the last run was cut short"
  elif [[ "$now" == "$p_new" ]]; then
    log "the last update was cut short before its checks; checking it now"
    compose up -d >/dev/null || roll_back "$p_kind" "$p_new" "$p_old" "$p_file" "could not be deployed"
    settle "$p_kind" "$p_new" "$p_old" "$p_file"
  elif [[ "$now" == "$p_old" ]]; then
    log "the last update was cut short before the switch; staying on $p_old"
    compose up -d >/dev/null || die "cannot redeploy $p_old after an update that was cut short"
    rm -f "$pending"
  else
    log "the compose file was changed by hand since the last update was cut short; carrying on from there"
    rm -f "$pending"
  fi
fi

have=$(pinned "$part") || die "expected exactly one $IMAGE@sha256:<digest> in $COMPOSE_FILE"
kinds=("$part")
if [[ "$part" == litellm ]]; then
  kinds+=(postgres)
  pg_have=$(pinned postgres) || die "expected exactly one postgres@sha256:<digest> in $COMPOSE_FILE"
fi
if [[ "$action" != dry-run ]]; then
  for kind in "${kinds[@]}"; do
    [[ "$(running_image "$(container_of "$kind")")" == "$(repo_of "$kind")@$(pinned "$kind")" ]] \
      || die "the container $(container_of "$kind") does not run the image that $COMPOSE_FILE pins. Redeploy it: docker compose -p $COMPOSE_PROJECT -f $COMPOSE_FILE up -d"
  done
fi

# --------------------------------------------------------------- rollback by hand
if [[ "$action" == rollback ]]; then
  [[ -s "$previous" ]] || die "there is no earlier release on record"
  read -r p_old p_file < "$previous"
  [[ "$p_old" != "$have" ]] || die "the release before the last update already runs"
  if (( ! has_data )); then log "going back from $(version_of "$have") to $(version_of "$p_old")."
  else log "going back from $(version_of "$have") to $(version_of "$p_old"), with the data saved in $p_file."; fi
  if [[ "$part" == egress ]]; then log "LiteLLM's requests are interrupted for a few seconds."
  elif [[ "$part" == tinfoil ]]; then log "Requests to Tinfoil are interrupted for a few seconds."
  elif [[ "$part" == webui ]]; then log "Chats, accounts and uploads made since then are lost (a copy of the current data is kept)."
  else log "Keys, budgets and spend recorded since then are lost (a copy of the current database is kept)."; fi
  if (( ! yes )); then
    read -r -p "Continue? [y/N] " a </dev/tty || a=n
    [[ "$a" == [Yy]* ]] || { log "nothing was changed"; exit 0; }
  fi
  bad="$have rolled-back-by-hand"
  restore "$p_file" "$p_old" || die "could not restore $p_file; $name is stopped (README, \"Restoring by hand\")"
  switch "$part" "$have" "$p_old" || die "could not redeploy $p_old"
  works_within "$HEALTH_TIMEOUT" "$part" "$p_old" || die "$p_old is deployed again but does not work; see: docker logs $CONTAINER"
  echo "$bad" >> "$skip"
  rm -f "$previous"
  notify "went back to $name $(version_of "$p_old"); the release just left will not be installed again on this host"
  exit 0
fi

# ----------------------------------------------------------------------- Postgres
pg_major() { docker buildx imagetools inspect "$1" --format '{{json .Image}}' | jq -r '[.. | objects | .Env? // empty | .[] | select(startswith("PG_MAJOR="))] | unique | join(",")'; }
pg_want=""
if [[ "$part" == litellm ]]; then
  pg_want=$(docker buildx imagetools inspect "postgres:$POSTGRES_TAG" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest') || pg_want=""
fi
if [[ "$action" == update-postgres ]]; then
  [[ "$pg_want" =~ ^sha256:[0-9a-f]{64}$ ]] || die "cannot resolve postgres:$POSTGRES_TAG"
  if [[ "$pg_want" == "$pg_have" ]]; then log "Postgres is up to date: postgres:$POSTGRES_TAG = $pg_want"; exit 0; fi
  old=$(pg_major "postgres@$pg_have") new=$(pg_major "postgres@$pg_want")
  [[ -n "$new" && "$old" == "$new" ]] || die "postgres:$POSTGRES_TAG is ${new:-unknown} and the data was made by ${old:-unknown}: a new major version needs a dump and restore by hand"
  works_within 120 || die "LiteLLM does not work now, so a new Postgres could not be judged. Nothing was changed"
  docker pull -q "postgres@$pg_want" >/dev/null || die "cannot pull postgres@$pg_want; nothing was changed"
  deploy postgres "$pg_want" "$pg_have" "before-postgres"
  exit 0
fi
if [[ "$pg_want" =~ ^sha256:[0-9a-f]{64}$ && "$pg_want" != "$pg_have" ]]; then
  msg="a newer build of postgres:$POSTGRES_TAG exists. Install it with: sudo litellm-update.sh --update-postgres"
  if [[ "$action" == dry-run ]]; then log "$msg"; else notify_once postgres "$pg_want" "$msg"; fi
fi

# ---------------------------------------------------------------- newest release due
now_s=$(date -u +%s)
field() { sed -n "s/^$1 //p" <<<"$2"; }
cur=$("$VERIFY_SCRIPT" "$IMAGE@$have") || die "the image that runs now ($have) does not pass verification. Nothing was changed; look at this now"
cur_ver=$(field version "$cur")
age=$(( (now_s - $(field signed "$cur")) / 86400 ))

tags=$(timeout 120 git ls-remote --tags --refs "$RELEASES_URL" "${tag_prefix}v*") || die "cannot list the releases at $RELEASES_URL"
mapfile -t newer < <(sed -n 's|^[0-9a-f]*[[:space:]]refs/tags/'"$tag_prefix"'\(v[0-9]*\.[0-9]*\.[0-9]*-h[0-9]*\)$|\1|p' <<<"$tags" | cat - <(echo "$cur_ver") \
  | sort -urV | sed "/^${cur_ver//./\\.}\$/,\$d" | head -25)
want="" want_ver=""
for v in "${newer[@]}"; do
  rc=0
  got=$("$VERIFY_SCRIPT" "$IMAGE:$v") || rc=$?
  if (( rc == 3 )); then log "$v has no image (yet)"; continue; fi
  (( rc == 0 )) || die "verification FAILED for $IMAGE:$v; nothing was changed. If this repeats, look at $RELEASES_URL/actions before updating by hand"
  d=$(field digest "$got") signed=$(field signed "$got")
  if grep -q "^$d " "$skip" 2>/dev/null; then log "$v failed or was rolled back here before; passing it over (listed in $skip)"; continue; fi
  (( signed <= now_s + 3600 )) || die "$v was signed in the future ($(date -u -d "@$signed" +%FT%RZ)); check this host's clock"
  if (( now_s - signed < MIN_RELEASE_AGE_HOURS * 3600 )); then
    log "$v is verified, but only $(( (now_s - signed) / 3600 )) h old; it is due at $MIN_RELEASE_AGE_HOURS h"
    continue
  fi
  want=$d want_ver=$v
  break
done

if [[ -z "$want" ]]; then
  if (( STALE_DAYS > 0 && age > STALE_DAYS )); then
    msg="WARNING: $name $cur_ver is $age days old and no newer one is due (limit $STALE_DAYS days). Images are rebuilt weekly, so the build has probably stopped: $RELEASES_URL/actions"
    if [[ "$action" == dry-run ]]; then log "$msg"; else notify_once stale "$(( now_s / 604800 ))" "$msg"; fi
  fi
  if [[ "$action" != dry-run ]] && ! works_within 120; then die "$name $cur_ver runs but does not work; see: docker logs $CONTAINER"; fi
  log "up to date: $name $cur_ver, $IMAGE@$have"
  exit 0
fi
if [[ "$action" == dry-run ]]; then log "verified update available: $name $cur_ver -> $want_ver, $IMAGE@$want"; exit 0; fi
if [[ "$MODE" == notify ]]; then
  notify_once available "$want" "verified update available: $name $cur_ver -> $want_ver. Install it with: sudo MODE=update litellm-update.sh"
  exit 0
fi

# ------------------------------------------------------------------------- update
works_within 120 || die "the running $name $cur_ver does not work, so a new release could not be judged. Nothing was changed; see: docker logs $CONTAINER"
[[ -w "$COMPOSE_FILE" && -w "$(dirname "$COMPOSE_FILE")" ]] || die "cannot write $COMPOSE_FILE or its folder; nothing was changed"
enough_space
log "updating: $name $cur_ver -> $want_ver ($want)"
# Pull first, so a failed download changes nothing.
docker pull -q "$IMAGE@$want" >/dev/null || die "cannot pull $IMAGE@$want; nothing was changed"
deploy "$part" "$want" "$have" "$cur_ver"
