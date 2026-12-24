#!/usr/bin/env bash
# Start Open WebUI the way deploy/stack.yml does, with an image from the local
# Docker daemon and a stand-in for LiteLLM, and test it.
#
#   ci/smoke-test-webui.sh IMAGE
#
# Uses its own compose project, volume and folder, but the stack's container
# and network names: don't run it on a host where the stack itself runs.
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?usage: smoke-test-webui.sh IMAGE}
for c in litellm open-webui; do ! docker inspect $c >/dev/null 2>&1 || { echo "a container named $c exists already" >&2; exit 2; }; done
t=$(mktemp -d)
chmod 711 "$t"
export COMPOSE_PROFILES=webui
compose() { docker compose --progress quiet -p webui-smoke -f "$t/compose.yaml" "$@"; }
priv() { if [[ $(id -u) = 0 ]]; then "$@"; else sudo "$@"; fi; }
cleanup() {
  local rc=$?
  (( rc == 0 )) || docker logs --tail 60 open-webui 2>&1 || true
  docker rm -f litellm >/dev/null 2>&1 || true
  compose down -v >/dev/null 2>&1 || true
  priv rm -rf "$t"
}
trap cleanup EXIT
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }

sed -E "s|^( *image: )ghcr.io/benheise/hardened-open-webui@.*|\1$image|" deploy/stack.yml > "$t/compose.yaml"
grep -qF "image: $image" "$t/compose.yaml" || fail "could not put $image in the stack"
mkdir -p "$t/secrets/webui"
key=sk-smoke$(openssl rand -hex 16) pw=$(openssl rand -hex 16) secret=$(openssl rand -hex 32)
printf %s "$key" > "$t/secrets/webui/OPENAI_API_KEY"
printf %s "$pw" > "$t/secrets/webui/WEBUI_ADMIN_PASSWORD"
printf %s "$secret" > "$t/secrets/webui/WEBUI_SECRET_KEY"
printf %s admin@localhost > "$t/secrets/webui/WEBUI_ADMIN_EMAIL"
chmod 400 "$t"/secrets/webui/*
priv chown -R 65532:65532 "$t/secrets/webui"

compose up -d --no-deps open-webui
cat > "$t/mock.py" <<'PY'
import json, os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
class H(BaseHTTPRequestHandler):
    def reply(self, body):
        good = self.headers.get("Authorization") == "Bearer " + os.environ["KEY"]
        data = json.dumps(body if good else {"error": "bad key"}).encode()
        self.send_response(200 if good else 401)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        self.reply({"object": "list", "data": [{"id": "mock", "object": "model", "owned_by": "x"}]})
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.reply({"id": "1", "object": "chat.completion", "model": "mock", "choices": [
            {"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "hello from mock"}}]})
ThreadingHTTPServer(("0.0.0.0", 4000), H).serve_forever()
PY
chmod 644 "$t/mock.py"
docker run -d --name litellm --network litellm-webui -e "KEY=$key" -v "$t/mock.py:/mock.py:ro" --entrypoint python "$image" /mock.py >/dev/null

base=http://127.0.0.1:3000
wait_healthy() {
  for (( i = 0; i < 100; i++ )); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' open-webui)" != healthy ]] || return 0
    [[ "$(docker inspect -f '{{.RestartCount}}' open-webui)" = 0 ]] || fail "the container restarts"
    sleep 3
  done
  fail "not healthy after 5 minutes"
}
wait_healthy
ok "healthy: migrations applied, database ready"
code() { curl -s -o /dev/null -w '%{http_code}' -m 20 -H 'Content-Type: application/json' "$@"; }
sign_in() { curl -s -m 20 -H 'Content-Type: application/json' -d "{\"email\":\"admin@localhost\",\"password\":\"$pw\"}" $base/api/v1/auths/signin | jq -r '.token // empty'; }
page=$(curl -fsi $base/)
grep -q 'Open WebUI' <<<"$page" || fail "no page, or its name is gone"
grep -qi '^content-security-policy: default-src' <<<"$page" || fail "no content security policy"
[[ "$(curl -fs $base/static/favicon.png | head -c 4 | od -An -c | tr -d ' ')" == '211PNG' ]] || fail "no logo"
ok "the page loads, with its branding and security headers"
origin=$(curl -si -H 'Origin: http://evil.example' $base/api/config)
! grep -qi '^access-control-allow-origin' <<<"$origin" || fail "another site may read answers"
ok "other sites can't read it"
[[ "$(code $base/api/models)" =~ ^40[13]$ ]] || fail "answers without signing in"
signup=$(code -d '{"name":"x","email":"x@example.com","password":"Password-123"}' $base/api/v1/auths/signup)
[[ "$signup" == 403 ]] || fail "sign-up answered $signup"
[[ "$(code -d '{"email":"admin@localhost","password":"wrong"}' $base/api/v1/auths/signin)" =~ ^40 ]] || fail "a wrong password works"
token=$(sign_in)
[[ -n "$token" ]] || fail "the administrator can't sign in"
ok "only the administrator can sign in; nobody can sign up"
api() { curl -s -m 30 -H "Authorization: Bearer $token" -H 'Content-Type: application/json' "${@:2}" "$base$1"; }
[[ "$(api /api/models | jq -r '[.data[].id] | join(",")')" == mock ]] || fail "it doesn't list exactly LiteLLM's models"
answer=$(api /api/chat/completions -d '{"model":"mock","stream":false,"messages":[{"role":"user","content":"smoke-prompt"}]}')
[[ "$(jq -r '.choices[0].message.content' <<<"$answer")" == "hello from mock" ]] || fail "no answer: $answer"
ok "lists LiteLLM's models and answers a chat"

docker exec -i open-webui python - <<'PY' || fail "it can reach something it should not"
import socket, sys
for host, port in (("1.1.1.1", 443), ("140.82.112.3", 443), ("db", 5432)):
    try:
        socket.create_connection((host, port), timeout=4).close()
    except OSError:
        continue
    sys.exit(f"reached {host}:{port}")
PY
ok "can't reach the internet or the database"

seen=$(docker inspect open-webui) logs=$(docker logs open-webui 2>&1)
for s in "$key" "$pw" "$secret"; do
  ! grep -qF "$s" <<<"$seen" || fail "a secret shows in docker inspect"
  ! grep -qF "$s" <<<"$logs" || fail "a secret is in the log"
done
! grep -q smoke-prompt <<<"$logs" || fail "a prompt is in the log"
grep -q '"\?audit_level\|AUDIT\|METADATA' <<<"$logs" || fail "no audit lines in the log"
ok "no secrets in docker inspect or the log; no prompts in the log"

# The same steps as the updater: save, change, restore.
folder() { api /api/v1/folders/ | jq -r '[.[].name] | sort | join(",")'; }
api /api/v1/folders/ -d '{"name":"before"}' >/dev/null
[[ "$(folder)" == before ]] || fail "could not make a folder"
docker exec open-webui python /app/data.py backup > "$t/backup"
docker run --rm -i --network none --entrypoint python "$image" /app/data.py check < "$t/backup" || fail "the backup is not complete"
if head -c 2000 "$t/backup" | docker run --rm -i --network none --entrypoint python "$image" /app/data.py check 2>/dev/null; then fail "accepts a backup that was cut off"; fi
api /api/v1/folders/ -d '{"name":"later"}' >/dev/null
[[ "$(folder)" == before,later ]] || fail "could not make a second folder"
compose stop open-webui
data() { docker run --rm -i --network none --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges -v webui-smoke_webui-data:/app/backend/data --entrypoint python "$image" /app/data.py "$1"; }
if head -c 2000 "$t/backup" | data restore 2>/dev/null; then fail "restores a backup that was cut off"; fi
data restore < "$t/backup" || fail "could not restore"
compose start open-webui
wait_healthy
sleep 1
token=$(sign_in)
[[ "$(folder)" == before ]] || fail "the restored data is not what was saved: $(folder)"
ok "backup and restore bring back exactly what was saved; a cut-off backup is refused"

docker exec -i open-webui python - <<'PY' || fail "the image holds something it should not"
import os, sys
bad = [p for d in ("/bin", "/usr/bin", "/sbin", "/usr/sbin", "/usr/local/bin") for n in
       ("sh", "bash", "dash", "busybox", "env", "apt", "apt-get", "dpkg", "apk", "pip", "pip3", "curl", "wget", "node", "gcc")
       if os.path.lexists(p := os.path.join(d, n))]
for root, dirs, files in os.walk("/", followlinks=False):
    if root in ("/proc", "/sys", "/dev", "/tmp", "/run/secrets", "/app/backend/data"):
        dirs[:] = []
        continue
    for n in files + dirs:
        p = os.path.join(root, n)
        st = os.lstat(p)
        if not os.path.islink(p) and st.st_mode & 0o6000:
            bad.append("setuid " + p)
        if root.startswith(("/app", "/usr", "/opt")) and st.st_uid == os.getuid() and p != "/app/backend/data":
            bad.append("writable " + p)
status = dict(l.split(":", 1) for l in open("/proc/self/status"))
if int(status["CapEff"], 16) or os.getuid() != 65532:
    bad.append("privileges")
for name in ("LICENSE", "LICENSE_HISTORY", "LICENSE_NOTICE"):
    if not os.path.exists("/app/" + name):
        bad.append("no " + name)
import bz2, ctypes, lzma, sqlite3, ssl, uuid, zlib  # the system libraries it needs are there
import lxml.etree, numpy, PIL.Image, psycopg, xmlsec
print("\n".join(bad[:20]))
sys.exit(bool(bad))
PY
ok "no shell, package manager or setuid file; nothing the process owns; no capabilities"
logs=$(docker logs open-webui 2>&1)
! grep -E 'Traceback|ModuleNotFound|No such file' <<<"$logs" || fail "errors in the log"
docker stats --no-stream --format '      {{.Name}}: {{.MemUsage}}' open-webui
echo "smoke-test-webui.sh: all passed"
