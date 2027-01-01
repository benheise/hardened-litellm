#!/usr/bin/env bash
# Test deploy/pi-updater/litellm-update.sh against stand-ins for docker, git
# and verify-image.sh: no daemon, network or registry. Each case starts from a
# deployment that runs v1.0.0-h1 while v1.1.0-h1 is published.
#
#   ci/test-updater.sh
set -euo pipefail
cd "$(dirname "$0")/.."
script=$PWD/deploy/pi-updater/litellm-update.sh
top=$(mktemp -d)
trap 'rm -rf "$top"' EXIT
d() { printf 'sha256:'; printf "$1%.0s" {1..64}; }
A=$(d a) B=$(d b) C=$(d c) P=$(d d) Q=$(d e)
img=ghcr.io/benheise/hardened-litellm web=ghcr.io/benheise/hardened-open-webui
out_=ghcr.io/benheise/hardened-egress tin=ghcr.io/benheise/hardened-tinfoil-proxy
W=$(d 1) X=$(d 2) Y=$(d 3) Z=$(d 4) U=$(d 5) V=$(d 6)

mkdir "$top/bin"
# State in $T: tags, running, running-db, bad (digests that never work),
# down (nothing works), nopull, noup, nodump, norestore, pgtag, db, calls;
# with webui also: running-web, web-data; with egress: running-egress;
# with tinfoil: running-tinfoil.
cat > "$top/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$T/calls"
case "$*" in
  info*) echo / ;;
  "buildx imagetools inspect postgres:"*Manifest*) echo "{\"digest\":\"$(cat "$T/pgtag")\"}" ;;
  "buildx imagetools inspect postgres"*Image*) echo "{\"linux/arm64\":{\"config\":{\"Env\":[\"PG_MAJOR=$(grep -qF "$(cut -d@ -f2 <<<"$4" | cut -d' ' -f1)" "$T/pg18" 2>/dev/null && echo 18 || echo 17)\"]}}}" ;;
  "inspect litellm-db"*) cat "$T/running-db" ;;
  "inspect open-webui"*) cat "$T/running-web" ;;
  compose*"config --services") echo litellm; echo db; [[ ! -e "$T/running-web" ]] || echo open-webui; [[ ! -e "$T/running-egress" ]] || echo egress; [[ ! -e "$T/running-tinfoil" ]] || echo tinfoil ;;
  "inspect litellm-egress"*) cat "$T/running-egress" ;;
  "inspect litellm-tinfoil"*) cat "$T/running-tinfoil" ;;
  "exec litellm python -c"*'"tinfoil", 3301'*) [[ ! -e "$T/down" ]] && ! grep -qF "$(cut -d@ -f2 "$T/running-tinfoil")" "$T/bad" ;;
  "exec litellm python -c"*egress:3128*|"exec litellm python -c"*'"egress", 3128'*) [[ ! -e "$T/down" ]] && ! grep -qF "$(cut -d@ -f2 "$T/running-egress")" "$T/bad" ;;
  "exec open-webui python -c"*) [[ ! -e "$T/down" ]] && ! grep -qF "$(cut -d@ -f2 "$T/running-web")" "$T/bad" ;;
  "exec open-webui python /app/data.py backup") cat "$T/web-data" ;;
  "run "*"data.py check") cat >/dev/null ;;
  "run "*"data.py backup") cat "$T/web-data" ;;
  "run "*"data.py restore") [[ ! -e "$T/norestore" ]] && cat > "$T/web-data" ;;
  "volume ls"*) echo litellm_webui-data ;;
  compose*"stop open-webui") ;;
  "inspect litellm"*) cat "$T/running" ;;
  "image inspect"*) echo "HARDENED_VERSION=$(sed -n "s/ $(cut -d@ -f2 <<<"$3" | cut -d' ' -f1)\$//p" "$T/versions")" ;;
  "exec litellm python"*) [[ ! -e "$T/down" ]] && ! grep -qF "$(cut -d@ -f2 "$T/running")" "$T/bad" && ! grep -qF "$(cut -d@ -f2 "$T/running-db")" "$T/bad" ;;
  *pg_isready*) ;;
  *pg_dump*) [[ ! -e "$T/nodump" ]] && cat "$T/db" ;;
  *"pg_restore --list") cat >/dev/null ;;
  *dropdb*) [[ ! -e "$T/norestore" ]] && : > "$T/db" ;;
  *createdb*) ;;
  *pg_restore*) cat > "$T/db" ;;
  pull*) [[ ! -e "$T/nopull" ]] ;;
  compose*"stop litellm" | compose*"up -d db" | logs* | "image rm"*) ;;
  compose*"up -d")
    new=$(sed -n 's/^ *image: \(.*hardened-litellm@.*\)/\1/p' "$T/compose.yaml") pg=$(sed -n 's/^ *image: \(postgres.*\)/\1/p' "$T/compose.yaml")
    [[ -e "$T/noup" ]] && grep -qF "${new#*@}" "$T/noup" && exit 1
    [[ "$new" == "$(cat "$T/running")" ]] || echo "migrated by ${new#*@}" >> "$T/db"
    echo "$new" > "$T/running"; echo "$pg" > "$T/running-db"
    if [[ -e "$T/running-web" ]]; then
      web=$(sed -n 's/^ *image: \(.*hardened-open-webui@.*\)/\1/p' "$T/compose.yaml")
      [[ "$web" == "$(cat "$T/running-web")" ]] || echo "migrated by ${web#*@}" >> "$T/web-data"
      echo "$web" > "$T/running-web"
    fi
    [[ ! -e "$T/running-egress" ]] || sed -n 's/^ *image: \(.*hardened-egress@.*\)/\1/p' "$T/compose.yaml" > "$T/running-egress"
    [[ ! -e "$T/running-tinfoil" ]] || sed -n 's/^ *image: \(.*hardened-tinfoil-proxy@.*\)/\1/p' "$T/compose.yaml" > "$T/running-tinfoil"
    [[ ! -e "$T/kill" ]] || { rm "$T/kill"; kill -9 "$PPID"; } ;;
  *) echo "stub docker: unexpected: $*" >&2; exit 99 ;;
esac
STUB
cat > "$top/bin/git" <<'STUB'
#!/usr/bin/env bash
while read -r t; do case $t in ${*: -1}) printf '%040d\trefs/tags/%s\n' 0 "$t" ;; esac; done < "$T/tags"
STUB
cat > "$top/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "${*: -1} | $*" >> "$T/http"
STUB
cat > "$top/bin/sleep" <<'STUB'
#!/usr/bin/env bash
exec /bin/sleep 0.2
STUB
# versions: "<version> <digest>", age-<version>: hours since it was signed
cat > "$top/verify" <<'STUB'
#!/usr/bin/env bash
echo "verify $1" >> "$T/calls"
case "$1" in
  *@*) dg=${1#*@}; v=$(sed -n "s/ $dg\$//p" "$T/versions") ;;
  *) v=${1##*:}; dg=$(sed -n "s/^$v //p" "$T/versions") ;;
esac
[[ -n "$dg" && -n "$v" ]] || exit 3
! grep -qx "$v" "$T/unsigned" 2>/dev/null || { echo "REFUSED" >&2; exit 1; }
echo "digest $dg"; echo "version $v"; echo "signed $(( $(date +%s) - $(cat "$T/age-$v") * 3600 ))"
STUB
chmod +x "$top/bin/"* "$top/verify"

failed=0 name=""
start() {
  name=$1 T=$(mktemp -d "$top/case.XXXX")
  export T
  printf 'v1.0.0-h1\nv1.1.0-h1\nv1.1.0-rc.1\nv0.9.0-h1\nnightly\n' > "$T/tags"
  printf 'v1.0.0-h1 %s\nv1.1.0-h1 %s\n' "$A" "$B" > "$T/versions"
  echo 200 > "$T/age-v1.0.0-h1"; echo 100 > "$T/age-v1.1.0-h1"
  echo "$img@$A" > "$T/running"; echo "postgres@$P" > "$T/running-db"; echo "$P" > "$T/pgtag"
  echo "original data" > "$T/db"; : > "$T/bad"; : > "$T/calls"; : > "$T/http"
  printf 'services:\n  litellm:\n    # image: %s@%s\n    image: %s@%s\n  db:\n    image: postgres@%s\n' "$img" "$C" "$img" "$A" "$P" > "$T/compose.yaml"
  printf 'MODE=update\nCOMPOSE_FILE="%s"\nHEALTH_TIMEOUT=1\nMIN_FREE_GB=0\nNOTIFY_URL=http://notify\nPING_URL=http://ping\n' "$T/compose.yaml" > "$T/conf"
}
run() { # [VAR=VALUE...] [--flag...]: sets rc and out
  local env=() flags=() a
  for a in "$@"; do case $a in --*) flags+=("$a") ;; *) env+=("$a") ;; esac; done
  rc=0
  out=$(env PATH="$top/bin:$PATH" CONFIG="$T/conf" STATE_DIR="$T/state" VERIFY_SCRIPT="$top/verify" "${env[@]}" "$script" "${flags[@]}" 2>&1) || rc=$?
}
expect() { # RC LITELLM-DIGEST TEXT [POSTGRES-DIGEST]
  local pin pg=${4:-$P}
  pin=$(sed -n 's/^    image: .*hardened-litellm@//p' "$T/compose.yaml")
  if [[ "$rc" == "$1" && "$pin" == "$2" && "$(cut -d@ -f2 "$T/running")" == "$2" && "$(cut -d@ -f2 "$T/running-db")" == "$pg" && "$out" == *"$3"* ]]; then
    echo "ok    $name"
  else
    failed=$((failed + 1))
    printf 'FAIL  %s: rc %s (want %s), pinned %.12s (want %.12s)\n%s\n' "$name" "$rc" "$1" "$pin" "$2" "$out"
  fi
}
claim() { local what=$1; shift; if "$@"; then echo "ok      $what"; else failed=$((failed + 1)); echo "FAIL    $what"; fi; }
absent() { ! grep -q "$@"; }
newer() { echo v1.2.0-h1 >> "$T/tags"; echo "v1.2.0-h1 $C" >> "$T/versions"; echo "$1" > "$T/age-v1.2.0-h1"; }

start "updates to a verified release"; run; expect 0 "$B" "updated LiteLLM to v1.1.0-h1 (was v1.0.0-h1)"
claim "saved the database first" grep -qx "original data" "$T"/state/backups/v1.0.0-*.dump
claim "leaves no unfinished marker" test ! -e "$T/state/pending"
claim "sends a message and a ping" grep -q '^http://ping |' "$T/http"
claim "left the comment alone" grep -q "# image: $img@$C" "$T/compose.yaml"
run; expect 0 "$B" "up to date"
newer 80; run; expect 0 "$C" "updated LiteLLM to v1.2.0-h1"
claim "removes the image before the previous one" grep -q "^image rm $img@$A" "$T/calls"

start "rollback by hand restores release and database"; run; echo "later data" >> "$T/db"; run --rollback --yes; expect 0 "$A" "went back to LiteLLM v1.0.0-h1"
claim "the old data is back" absent "later data" "$T/db"
claim "the newer data was saved" grep -q "later data" "$T"/state/backups/before-restore-*.dump
run; expect 0 "$A" "passing it over"
run --rollback --yes; expect 1 "$A" "no earlier release"

start "young release is passed over for the one before it"; newer 5; run; expect 0 "$B" "v1.2.0-h1 is verified, but only 5 h old"
run MIN_RELEASE_AGE_HOURS=0; expect 0 "$C" "updated LiteLLM to v1.2.0-h1"
start "only a young release: waits"; echo 5 > "$T/age-v1.1.0-h1"; run; expect 0 "$A" "up to date: LiteLLM v1.0.0-h1"
start "bad signature stops the run"; newer 80; echo v1.2.0-h1 > "$T/unsigned"; run; expect 1 "$A" "verification FAILED"
claim "pings the failure" grep -q '^http://ping/fail' "$T/http"
start "running image that fails verification is reported"; echo v1.0.0-h1 > "$T/unsigned"; run; expect 1 "$A" "does not pass verification"
start "tag without an image is passed over"; echo v1.3.0-h1 >> "$T/tags"; run; expect 0 "$B" "v1.3.0-h1 has no image"
start "older releases and pre-releases are never looked at"; run
claim "$name" absent -E 'verify .*:(v0.9.0-h1|v1.1.0-rc.1|nightly|v1.0.0-h1)' "$T/calls"
start "v1.10.0-h1 is newer than v1.9.0-h1"; printf 'v1.9.0-h1\nv1.10.0-h1\n' >> "$T/tags"; printf 'v1.9.0-h1 %s\nv1.10.0-h1 %s\n' "$Q" "$C" >> "$T/versions"; echo 90 | tee "$T/age-v1.9.0-h1" > "$T/age-v1.10.0-h1"; run; expect 0 "$C" "updated LiteLLM to v1.10.0-h1"
start "signed in the future is refused"; echo -48 > "$T/age-v1.1.0-h1"; run; expect 1 "$A" "in the future"

start "dry run changes nothing"; run --dry-run; expect 0 "$A" "verified update available: LiteLLM v1.0.0-h1 -> v1.1.0-h1"
claim "and stays silent" test ! -s "$T/http"
start "notify mode only reports"; run MODE=notify; expect 0 "$A" "verified update available"; run MODE=notify
claim "and reports once per release" test "$(grep -c '^http://notify' "$T/http")" = 1

start "failed release is rolled back with its database"; echo "$B" > "$T/bad"; run; expect 1 "$A" "went back to $A, which works"
claim "the database was restored" grep -qx "original data" "$T/db"
claim "no trace of the new release's migration" absent "migrated by $B" "$T/db"
run; expect 0 "$A" "passing it over"
start "broken LiteLLM is not updated"; echo "$A" > "$T/bad"; run; expect 1 "$A" "could not be judged"
start "refused deployment is rolled back"; echo "$B" > "$T/noup"; run; expect 1 "$A" "could not be deployed"
start "failed restore stops loudly"; echo "$B" > "$T/bad"; touch "$T/norestore"; run
claim "$name" grep -q "could not be restored" <<<"$out"
start "no backup, no update"; touch "$T/nodump"; run; expect 1 "$A" "could not save the data"
start "failed pull changes nothing"; touch "$T/nopull"; run; expect 1 "$A" "cannot pull"
start "full disk stops the update"; run MIN_FREE_GB=999999; expect 1 "$A" "GB free"

start "killed after the switch: next run finishes"; touch "$T/kill"; run
claim "leaves an unfinished marker" test -s "$T/state/pending"
run; expect 0 "$B" "cut short before its checks"
start "killed after the switch to a bad release: next run rolls back"; touch "$T/kill"; echo "$B" > "$T/bad"; run
run; expect 1 "$A" "went back to $A, which works"
start "torn compose file is restored"; run; f=$(ls "$T"/state/backups/*.dump)
echo "litellm $B $A $f" > "$T/state/pending"; head -c 20 "$T/compose.yaml.previous" > "$T/compose.yaml"; run --status; run
claim "$name" grep -q "restoring the saved copy" <<<"$out"

start "newer Postgres is only reported"; echo "$Q" > "$T/pgtag"; run; expect 0 "$B" "a newer build of postgres"
run --update-postgres; expect 0 "$B" "updated Postgres" "$Q"
start "bad Postgres is rolled back"; echo "$Q" > "$T/pgtag"; echo "$Q" > "$T/bad"; run --update-postgres; expect 1 "$A" "went back to $P"
start "new Postgres major version is refused"; echo "$Q" > "$T/pgtag"; echo "$Q" > "$T/pg18"; run --update-postgres; expect 1 "$A" "new major version"

start "old release warns"; sed -i /v1.1.0-h1/d "$T/tags"; echo 1000 > "$T/age-v1.0.0-h1"; run; expect 0 "$A" "is 41 days old"
start "container that is not on the pinned digest is reported"; echo "$img@$C" > "$T/running"; run
claim "$name" grep -q "does not run the image" <<<"$out"
start "bad settings are reported"; run HEALTH_TIMEOUT=0; expect 1 "$A" "at least 1"
start "settings are data, not code"; printf 'POSTGRES_TAG=$(touch %s/pwned)\nPATH=/nowhere\n' "$T" >> "$T/conf"; run; expect 0 "$B" "ignoring unknown setting PATH"
claim "nothing was executed" test ! -e "$T/pwned"
start "keeps the newest backups"; for _ in 1 2 3 4; do run --backup; /bin/sleep 1; done; run --backup KEEP_BACKUPS=2
claim "$name" test "$(find "$T/state/backups" -name '*.dump' | wc -l)" = 2
start "a second run at the same time does nothing"; mkdir -p "$T/state"
exec 8>"$T/state/lock"; flock 8; run; expect 0 "$A" "another run is in progress"; exec 8>&-

with_webui() { # also runs Open WebUI v0.1.0-h1, and v0.2.0-h1 is published
  printf '  open-webui:\n    image: %s@%s\n' "$web" "$W" >> "$T/compose.yaml"
  echo "$web@$W" > "$T/running-web"; echo "original chats" > "$T/web-data"
  printf 'webui-v0.1.0-h1\nwebui-v0.2.0-h1\n' >> "$T/tags"
  printf 'v0.1.0-h1 %s\nv0.2.0-h1 %s\n' "$W" "$X" >> "$T/versions"
  echo 200 > "$T/age-v0.1.0-h1"; echo 100 > "$T/age-v0.2.0-h1"
}
web_is() { claim "$2" test "$(cut -d@ -f2 "$T/running-web") $(sed -n 's/^    image: .*open-webui@//p' "$T/compose.yaml")" = "$1 $1"; }
start "Open WebUI: one run updates both"; with_webui; run; expect 0 "$B" "updated Open WebUI to v0.2.0-h1 (was v0.1.0-h1)"
web_is "$X" "Open WebUI runs the new release"
claim "saved its data first" grep -qx "original chats" "$T"/state/webui/backups/v0.1.0-*.tar.gz
claim "one ping for the two" test "$(grep -c '^http://ping |' "$T/http")" = 1
run --webui --rollback --yes; expect 0 "$B" "went back to Open WebUI v0.1.0-h1"
web_is "$W" "only Open WebUI went back"
claim "with its data" grep -qx "original chats" "$T/web-data"
claim "and without the later data" absent "migrated by $X" "$T/web-data"
start "Open WebUI: a failed release is rolled back, and LiteLLM's stays"; with_webui; echo "$X" > "$T/bad"; run; expect 1 "$B" "Open WebUI v0.2.0-h1 did not work"
web_is "$W" "Open WebUI is back"
claim "its data was restored" absent "migrated by $X" "$T/web-data"
claim "pings the failure once" test "$(grep -c '^http://ping' "$T/http")" = 1
start "Open WebUI: updated although LiteLLM's update failed"; with_webui; echo "$B" > "$T/bad"; run; expect 1 "$A" "went back to $A, which works"
web_is "$X" "Open WebUI was updated"
start "Open WebUI: failed restore stops loudly"; with_webui; echo "$X" > "$T/bad"; touch "$T/norestore"; run --webui
claim "$name" grep -q "Open WebUI is stopped" <<<"$out"
start "Open WebUI: killed after the switch, next run finishes"; with_webui; run --litellm; touch "$T/kill"; run --webui
run; expect 0 "$B" "cut short before its checks"
web_is "$X" "and Open WebUI is updated"
start "Open WebUI: dry run and status cover both"; with_webui; run --dry-run; expect 0 "$A" "verified update available: Open WebUI v0.1.0-h1 -> v0.2.0-h1"
run --status; claim "status names both" test "$(grep -c 'it works' <<<"$out")" = 2

with_egress() { # also runs the proxy v3.0.0-h1, and v3.0.0-h2 is published
  printf '  egress:\n    image: %s@%s\n' "$out_" "$Y" >> "$T/compose.yaml"
  echo "$out_@$Y" > "$T/running-egress"
  printf 'egress-v3.0.0-h1\negress-v3.0.0-h2\n' >> "$T/tags"
  printf 'v3.0.0-h1 %s\nv3.0.0-h2 %s\n' "$Y" "$Z" >> "$T/versions"
  echo 200 > "$T/age-v3.0.0-h1"; echo 100 > "$T/age-v3.0.0-h2"
}
egress_is() { claim "$2" test "$(cut -d@ -f2 "$T/running-egress") $(sed -n 's/^    image: .*egress@//p' "$T/compose.yaml")" = "$1 $1"; }
start "egress: one run updates all three"; with_webui; with_egress; run; expect 0 "$B" "updated the egress proxy to v3.0.0-h2 (was v3.0.0-h1)"
egress_is "$Z" "the proxy runs the new release"; web_is "$X" "and so does Open WebUI"
claim "one ping for all" test "$(grep -c '^http://ping |' "$T/http")" = 1
run; expect 0 "$B" "up to date: the egress proxy v3.0.0-h2"
run --egress --rollback --yes; expect 0 "$B" "went back to the egress proxy v3.0.0-h1"
egress_is "$Y" "only the proxy went back"
claim "LiteLLM's data was not touched" absent dropdb "$T/calls"
start "egress: a failed release is rolled back, and LiteLLM is updated"; with_egress; echo "$Z" > "$T/bad"; run; expect 1 "$B" "the egress proxy v3.0.0-h2 did not work"
egress_is "$Y" "the proxy is back"
run; expect 0 "$B" "passing it over"
start "egress: killed after the switch, next run finishes"; with_egress; touch "$T/kill"; run --egress; run; expect 0 "$B" "cut short before its checks"
egress_is "$Z" "and the proxy is updated"
start "egress: status, dry run and backup"; with_egress; run --status; expect 0 "$A" "refuses hosts that aren't listed"
run --dry-run; expect 0 "$A" "verified update available: the egress proxy v3.0.0-h1 -> v3.0.0-h2"
run --backup; expect 0 "$A" "data saved to"

with_tinfoil() { # also runs the Tinfoil proxy v0.4.0-h1, and v0.4.1-h2 is published
  printf '  tinfoil:\n    image: %s@%s\n' "$tin" "$U" >> "$T/compose.yaml"
  echo "$tin@$U" > "$T/running-tinfoil"
  printf 'tinfoil-v0.4.0-h1\ntinfoil-v0.4.1-h2\n' >> "$T/tags"
  printf 'v0.4.0-h1 %s\nv0.4.1-h2 %s\n' "$U" "$V" >> "$T/versions"
  echo 200 > "$T/age-v0.4.0-h1"; echo 100 > "$T/age-v0.4.1-h2"
}
tinfoil_is() { claim "$2" test "$(cut -d@ -f2 "$T/running-tinfoil") $(sed -n 's/^    image: .*tinfoil-proxy@//p' "$T/compose.yaml")" = "$1 $1"; }
start "tinfoil: one run updates all"; with_egress; with_tinfoil; run; expect 0 "$B" "updated the Tinfoil proxy to v0.4.1-h2 (was v0.4.0-h1)"
tinfoil_is "$V" "the Tinfoil proxy runs the new release"; egress_is "$Z" "and so does egress"
run --tinfoil --rollback --yes; expect 0 "$B" "went back to the Tinfoil proxy v0.4.0-h1"
tinfoil_is "$U" "only the Tinfoil proxy went back"
start "tinfoil: a failed release is rolled back, and LiteLLM is updated"; with_tinfoil; echo "$V" > "$T/bad"; run; expect 1 "$B" "the Tinfoil proxy v0.4.1-h2 did not work"
tinfoil_is "$U" "the Tinfoil proxy is back"
start "tinfoil: status says when it has no verified connection"; with_tinfoil; echo "$U" > "$T/bad"; run --tinfoil --status; expect 1 "$A" "it does NOT work"
start "tinfoil: status and backup"; with_tinfoil; run --status; expect 0 "$A" "connected to a Tinfoil enclave"
run --backup; expect 0 "$A" "data saved to"

if (( failed )); then echo "test-updater.sh: $failed failed"; exit 1; fi
echo "test-updater.sh: all passed"
