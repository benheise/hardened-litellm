#!/usr/bin/env bash
# Start deploy/stack.yml with an image from the local Docker daemon and test it.
#
#   ci/smoke-test.sh IMAGE
#
# Uses its own compose project, volume and folder, but the stack's container
# and network names: don't run it on a host where the stack itself runs.
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?usage: smoke-test.sh IMAGE}
! docker inspect litellm >/dev/null 2>&1 || { echo "a container named litellm exists already" >&2; exit 2; }
t=$(mktemp -d)
chmod 711 "$t"
compose() { docker compose --progress quiet -p litellm-smoke -f "$t/compose.yaml" "$@"; }
priv() { if [[ $(id -u) = 0 ]]; then "$@"; else sudo "$@"; fi; }
cleanup() {
  local rc=$?
  (( rc == 0 )) || docker logs --tail 60 litellm 2>&1 || true
  compose down -v >/dev/null 2>&1 || true
  priv rm -rf "$t"
}
trap cleanup EXIT
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }

sed -E "s|^( *image: )ghcr.io/benheise/hardened-litellm@.*|\1$image|" deploy/stack.yml > "$t/compose.yaml"
grep -qF "image: $image" "$t/compose.yaml" || fail "could not put $image in the stack"
sed 's|^litellm_settings:|  - model_name: mock\n    litellm_params: {model: openai/gpt-4o, api_key: x, mock_response: "hello from mock"}\n\nlitellm_settings:|' deploy/config.yaml > "$t/config.yaml"
mkdir -p "$t/secrets/litellm"
key=sk-smoke$(openssl rand -hex 16) pw=$(openssl rand -hex 16)
printf %s "$key" > "$t/secrets/litellm/LITELLM_MASTER_KEY"
printf %s "sk-$(openssl rand -hex 16)" > "$t/secrets/litellm/LITELLM_SALT_KEY"
printf %s "$pw" | tee "$t/secrets/litellm/DB_PASSWORD" > "$t/secrets/db_password"
chmod 644 "$t/config.yaml"; chmod 400 "$t"/secrets/litellm/* "$t/secrets/db_password"
priv chown -R 65532:65532 "$t/secrets/litellm"; priv chown 70:70 "$t/secrets/db_password"

compose up -d
api() { curl -s -m 20 -H "Authorization: Bearer $1" -H 'Content-Type: application/json' "${@:3}" "http://127.0.0.1:4000$2"; }
for (( i = 0; i < 100; i++ )); do
  [[ "$(docker inspect -f '{{.State.Health.Status}}' litellm)" != healthy ]] || break
  [[ "$(docker inspect -f '{{.RestartCount}}' litellm)" = 0 ]] || fail "the container restarts"
  sleep 3
done
[[ "$(docker inspect -f '{{.State.Health.Status}}' litellm)" == healthy ]] || fail "not healthy after 5 minutes"
ok "healthy: migrations applied, database connected"

[[ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:4000/v1/models)" == 401 ]] || fail "answers without a key"
ok "refuses a request without a key"
(( $(api "$key" /v1/models | jq '.data | length') > 0 )) || fail "no models"
vk=$(api "$key" /key/generate -d '{"models":["mock"],"max_budget":0.00001}' | jq -r .key)
[[ "$vk" == sk-* ]] || fail "could not make a virtual key"
ask='{"model":"mock","messages":[{"role":"user","content":"smoke-prompt"}]}'
[[ "$(api "$vk" /v1/chat/completions -d "$ask" | jq -r '.choices[0].message.content')" == "hello from mock" ]] || fail "no completion"
ok "answers a chat request with a virtual key"
ask2='{"model":"mock","max_tokens":10,"messages":[{"role":"user","content":"smoke-prompt"}]}'
[[ "$(api "$key" /v1/messages -d "$ask2" | jq -r '.content[0].text')" == "hello from mock" ]] || fail "no answer in the Anthropic format"
ok "answers in the Anthropic format"
for (( i = 0; i < 12; i++ )); do
  if grep -q budget_exceeded < <(api "$vk" /v1/chat/completions -d "$ask"); then break; fi
  sleep 5
done
(( i < 12 )) || fail "the budget did not stop requests"
ok "a spent budget stops requests"
grep -qi '<html' < <(curl -fs http://127.0.0.1:4000/ui/) || fail "no admin page"
login=$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$key\"}" http://127.0.0.1:4000/v2/login)
[[ "$login" == 200 ]] || fail "admin sign-in answered $login"
ok "admin page loads and signs in"
# Read each output in full first: a failed command must not look like "not found".
dump=$(docker exec litellm-db pg_dump -U litellm litellm) seen=$(docker inspect litellm litellm-db) logs=$(docker logs litellm 2>&1)
grep -q LiteLLM_SpendLogs <<<"$dump" || fail "could not read the database"
! grep -q smoke-prompt <<<"$dump" || fail "prompts are in the database"
! grep -qF -e "$key" -e "$pw" <<<"$seen" || fail "a secret shows in docker inspect"
! grep -qF -e "$key" -e "$pw" <<<"$logs" || fail "a secret is in the log"
ok "no prompts stored; no secrets in docker inspect or the log"

docker exec -i litellm python - <<'PY' || fail "the image holds something it should not"
import os, sys
bad = [p for d in ("/bin", "/usr/bin", "/sbin", "/usr/sbin", "/usr/local/bin") for n in
       ("sh", "bash", "ash", "busybox", "env", "apk", "nginx", "pgbouncer", "npm", "curl", "wget", "gcc")
       if os.path.lexists(p := os.path.join(d, n))]
for root, dirs, files in os.walk("/", followlinks=False):
    if root in ("/proc", "/sys", "/dev"):
        dirs[:] = []
        continue
    if root == "/app" and ".cache" in dirs:
        dirs.remove(".cache")  # a tmpfs in the stack
    for n in files + dirs:
        p = os.path.join(root, n)
        st = os.lstat(p)
        if not os.path.islink(p) and st.st_mode & 0o6000:
            bad.append("setuid " + p)
        if root.startswith(("/app", "/opt", "/usr", "/var/lib/litellm")) and st.st_uid == os.getuid():
            bad.append("writable " + p)
status = dict(l.split(":", 1) for l in open("/proc/self/status"))
if int(status["CapEff"], 16) or os.getuid() != 65532:
    bad.append("privileges")
print("\n".join(bad[:20]))
sys.exit(bool(bad))
PY
ok "no shell, package manager or setuid file; nothing the process owns; no capabilities"
[[ "$(getconf PAGESIZE)" == 4096 ]] || ok "page size $(getconf PAGESIZE)"
! grep -E 'Traceback|ModuleNotFound|No such file' <<<"$logs" || fail "errors in the log"
docker stats --no-stream --format '      {{.Name}}: {{.MemUsage}}'
echo "smoke-test.sh: all passed"
