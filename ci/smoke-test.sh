#!/usr/bin/env bash
# Start deploy/stack.yml with images from the local Docker daemon and test it.
#
#   ci/smoke-test.sh IMAGE EGRESS-IMAGE
#
# Uses its own compose project, volume and folder, but the stack's container
# and network names: don't run it on a host where the stack itself runs.
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?usage: smoke-test.sh IMAGE EGRESS-IMAGE} egress=${2:?usage: smoke-test.sh IMAGE EGRESS-IMAGE}
for c in litellm litellm-egress; do ! docker inspect $c >/dev/null 2>&1 || { echo "a container named $c exists already" >&2; exit 2; }; done
t=$(mktemp -d)
chmod 711 "$t"
compose() { docker compose --progress quiet -p litellm-smoke -f "$t/compose.yaml" "$@"; }
priv() { if [[ $(id -u) = 0 ]]; then "$@"; else sudo "$@"; fi; }
cleanup() {
  local rc=$?
  (( rc == 0 )) || docker logs --tail 60 litellm 2>&1 || true
  (( rc == 0 )) || docker logs --tail 20 litellm-egress 2>&1 || true
  docker rm -f smoke-provider smoke-tinfoil >/dev/null 2>&1 || true
  compose down -v >/dev/null 2>&1 || true
  priv rm -rf "$t"
}
trap cleanup EXIT
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }

sed -E "s|^( *image: )ghcr.io/benheise/hardened-litellm@.*|\1$image|; s|^( *image: )ghcr.io/benheise/hardened-egress@.*|\1$egress|" deploy/stack.yml > "$t/compose.yaml"
grep -qF "image: $image" "$t/compose.yaml" || fail "could not put $image in the stack"
grep -qF "image: $egress" "$t/compose.yaml" || fail "could not put $egress in the stack"
models='  - model_name: mock
    litellm_params: {model: openai/gpt-4o, api_key: x, mock_response: "hello from mock"}
  - model_name: home
    litellm_params: {model: hosted_vllm/home, api_key: x, api_base: "http://smoke-provider:8000/v1"}
  - model_name: elsewhere
    litellm_params: {model: openai/elsewhere, api_key: x, api_base: "https://elsewhere.example/v1", num_retries: 0}
'
awk -v m="$models" '/^model_list:/ { print; printf "%s", m; next } { print }' deploy/config.yaml > "$t/config.yaml"
{ cat deploy/egress-allow.txt; echo http://smoke-provider:8000; } > "$t/egress-allow.txt"
mkdir -p "$t/secrets/litellm"
key=sk-smoke$(openssl rand -hex 16) pw=$(openssl rand -hex 16)
printf %s "$key" > "$t/secrets/litellm/LITELLM_MASTER_KEY"
printf %s "sk-$(openssl rand -hex 16)" > "$t/secrets/litellm/LITELLM_SALT_KEY"
printf %s "$pw" | tee "$t/secrets/litellm/DB_PASSWORD" > "$t/secrets/db_password"
chmod 644 "$t/config.yaml" "$t/egress-allow.txt"; chmod 400 "$t"/secrets/litellm/* "$t/secrets/db_password"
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

# A stand-in for a model server at home, and one for the Tinfoil proxy: they
# answer with what they were sent.
stand_in='
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        sent = self.rfile.read(int(self.headers["Content-Length"])).decode()
        text = "I got: " + sent
        if self.path.endswith("/responses"):
            answer = {"id": "1", "object": "response", "created_at": 1, "status": "completed", "model": "home", "output": [
                {"type": "message", "id": "2", "status": "completed", "role": "assistant", "content": [{"type": "output_text", "text": text, "annotations": []}]}]}
        else:
            answer = {"id": "1", "object": "chat.completion", "created": 1, "model": "home", "choices": [
                {"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": text}}],
                "usage": {"prompt_tokens": 1000, "completion_tokens": 100, "total_tokens": 1100}}
        data = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
HTTPServer(("0.0.0.0", int(sys.argv[1])), H).serve_forever()'
docker run -d --name smoke-provider --network egress --entrypoint python "$image" -c "$stand_in" 8000 >/dev/null
docker run -d --name smoke-tinfoil --network litellm-egress --network-alias tinfoil --entrypoint python "$image" -c "$stand_in" 3301 >/dev/null
sleep 2
leaked="ghp_$(openssl rand -hex 18)" leaked2="sk-ant-api03-$(openssl rand -hex 24)" commit=$(openssl rand -hex 20)
said="[{\"role\":\"user\",\"content\":\"keys $leaked and $leaked2, commit $commit\"}]"
for path in /v1/chat/completions /v1/messages /v1/responses; do
  field=messages
  [[ $path != */responses ]] || field=input
  got=$(api "$key" $path -d "{\"model\":\"home\",\"max_tokens\":10,\"$field\":$said}")
  grep -q "I got: .*commit $commit" <<<"$got" || fail "no answer from the model server at home on $path: $got"
  ! grep -qF -e "$leaked" -e "$leaked2" <<<"$got" || fail "a key in a prompt reached the provider on $path"
  [[ "$(grep -o _REDACTED <<<"$got" | wc -l)" -ge 2 ]] || fail "no sign of the key filter on $path"
done
ok "keys in a prompt are replaced before it leaves, and a commit hash is not"

for m in deepseek-private kimi-private glm-private; do
  got=$(api "$key" /v1/chat/completions -d "{\"model\":\"$m\",\"messages\":[{\"role\":\"user\",\"content\":\"private-prompt\"}]}" -D "$t/headers")
  grep -q 'I got: .*private-prompt' <<<"$got" || fail "$m does not reach the Tinfoil proxy: $got"
  grep -Eqi '^x-litellm-response-cost: *[0-9.e-]*[1-9]' "$t/headers" || fail "$m has no price, so budgets don't count it"
done
! grep private-prompt < <(docker logs litellm-egress 2>&1) || fail "a private prompt went through egress unencrypted"
ok "private models go to the Tinfoil proxy, and have a price"

# Every address of this machine, those on Docker's networks included.
docker exec -i -e "HOST_ADDRESSES=$(hostname -I)" litellm python - <<'PY' || fail "LiteLLM can reach what it should not, or not what it should"
import os, socket, ssl, sys, urllib.error, urllib.request
bad = []
for host in ("1.1.1.1", *os.environ["HOST_ADDRESSES"].split()):
    for port in (22, 53, 443):
        try:
            socket.create_connection((host, port), 1).close()
            bad.append(f"direct connection to {host}:{port}")
        except ConnectionRefusedError:
            bad.append(f"{host} answers directly")
        except OSError:
            pass
try:
    bad.append("resolves example.com to " + socket.gethostbyname("example.com"))
except OSError:
    pass
context = ssl._create_unverified_context()  # only the way there is tested
url = "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
if len(urllib.request.urlopen(url, timeout=30, context=context).read()) < 100000:
    bad.append("no price list")
for url in ("https://example.com", "https://1.1.1.1", "http://example.com", "https://raw.githubusercontent.com:8443"):
    try:
        urllib.request.urlopen(url, timeout=10, context=context)
        bad.append("reached " + url)
    except OSError as e:
        if "403" not in str(e):
            bad.append(f"{url}: {e}")
print("\n".join(bad))
sys.exit(bool(bad))
PY
ok "LiteLLM has no way out but the proxy, which refuses hosts that aren't listed"
before=$(docker logs litellm 2>&1) # the next two requests fail, with a traceback
api "$key" /v1/chat/completions -d '{"model":"elsewhere","messages":[{"role":"user","content":"x"}]}' >/dev/null
grep -q 'denied "elsewhere.example:443"' < <(docker logs litellm-egress 2>&1) || fail "a provider that isn't listed was not refused"
docker stop -t 1 smoke-tinfoil >/dev/null
code=$(api "$key" /v1/chat/completions -m 60 -o "$t/answer" -w '%{http_code}' -d '{"model":"deepseek-private","messages":[{"role":"user","content":"private-prompt"}]}')
[[ "$code" == [45]* ]] || fail "deepseek-private answered with status $code while the Tinfoil proxy was off: $(cat "$t/answer")"
ok "without the Tinfoil proxy, private models fail instead of going elsewhere"
! grep -E 'denied "?(raw|api|gen)[a-z.]*:443' < <(docker logs litellm-egress 2>&1) || fail "a listed host was refused"
ok "LiteLLM's own requests go through the proxy"

grep -qi '<html' < <(curl -fs http://127.0.0.1:4000/ui/) || fail "no admin page"
login=$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$key\"}" http://127.0.0.1:4000/v2/login)
[[ "$login" == 200 ]] || fail "admin sign-in answered $login"
ok "admin page loads and signs in"
# Read each output in full first: a failed command must not look like "not found".
dump=$(docker exec litellm-db pg_dump -U litellm litellm) seen=$(docker inspect litellm litellm-db litellm-egress) logs=$(docker logs litellm 2>&1)
grep -q LiteLLM_SpendLogs <<<"$dump" || fail "could not read the database"
! grep -q smoke-prompt <<<"$dump" || fail "prompts are in the database"
! grep -qF -e "$key" -e "$pw" <<<"$seen" || fail "a secret shows in docker inspect"
! grep -qF -e "$key" -e "$pw" -e "$leaked" <<<"$logs" || fail "a secret is in the log"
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
! grep -E 'Traceback|ModuleNotFound|No such file' <<<"$before" || fail "errors in the log"
docker stats --no-stream --format '      {{.Name}}: {{.MemUsage}}'
echo "smoke-test.sh: all passed"
