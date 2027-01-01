#!/usr/bin/env bash
# Test OpenCode's setup scripts against a stand-in for LiteLLM's model list.
#
#   ci/test-opencode.sh bash | pwsh | powershell
#
# The argument is what runs: setup.sh, or setup.ps1 with that program. The
# results have to be the same. Needs jq, curl and python.
set -euo pipefail
cd "$(dirname "$0")/.."
with=${1:?usage: test-opencode.sh bash|pwsh|powershell}
py=$(command -v python3 || command -v python)
t=$(mktemp -d)
windows=0
if [[ "$with" != bash ]] && command -v cygpath >/dev/null; then windows=1 t=$(cygpath -m "$t"); fi
trap 'kill $server 2>/dev/null || true; rm -rf "$t"' EXIT
cat > "$t/server.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
MODELS = {"sk-all": ["deepseek-everyday", "glm-everyday", "deepseek-private", "kimi-private", "glm-private", "anthropic/claude-opus-5-6", "openai/gpt-6.2-sol", "unknown"],
          "sk-everyday": ["deepseek-everyday"], "sk-private": ["kimi-private"], "sk-none": ["unknown"]}
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        ids = MODELS.get(self.headers.get("Authorization", "")[7:])
        data = json.dumps({"data": [{"id": i} for i in ids]} if ids else {"error": "no"}).encode()
        self.send_response(200 if ids else 401)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
s = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(s.server_port))
s.serve_forever()
PY
"$py" "$t/server.py" "$t/port" & server=$!
for (( i = 0; i < 50; i++ )); do [[ ! -s "$t/port" ]] || break; sleep 0.1; done
url=http://127.0.0.1:$(cat "$t/port")

failed=0
claim() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $what"; else failed=$((failed + 1)); echo "FAIL  $what"; printf '%s\n' "${out:-}"; fi; }
start() { home=$t/$1; dir=$home/.config/opencode file=$dir/opencode.json; mkdir -p "$home"; }
run() { # KEY [URL] [keep]: sets rc and out
  local args=("${2:-$url}")
  rc=0
  if [[ "$with" == bash ]]; then
    [[ -z "${3:-}" ]] || args+=(--keep-providers)
    out=$(env -u XDG_CONFIG_HOME HOME="$home" NO_PROXY=127.0.0.1 bash deploy/opencode/setup.sh "${args[@]}" <<<"$1" 2>&1) || rc=$?
  else
    args=(-Url "${args[@]}")
    [[ -z "${3:-}" ]] || args+=(-KeepProviders)
    local env=(HOME="$home" NO_PROXY=127.0.0.1)
    (( ! windows )) || env+=(USERPROFILE="$(cygpath -w "$home")" HOMEDRIVE="${home%%:*}:" HOMEPATH="$(cygpath -w "$home" | cut -c3-)")
    out=$(env "${env[@]}" "$with" -NoProfile -ExecutionPolicy Bypass -File deploy/opencode/setup.ps1 "${args[@]}" <<<"$1" 2>&1) || rc=$?
  fi
}
is() { jq -e "$1" "$file"; } # a condition on the file that was written
stopped() { [[ "$rc" != 0 && "$out" == *"$1"* ]]; }

start new; run sk-all
claim "a new setup works" test "$rc" = 0
claim "the key is in its own file" test "$(cat "$dir/litellm-key")" = sk-all
claim "and not in opencode.json" bash -c "! grep -q sk-all '$file'"
claim "only the Pi's providers are on" is '.enabled_providers == ["pi-everyday", "pi-private", "pi-anthropic", "pi-openai"]'
claim "the address is filled in" is "[.provider[].options.baseURL] | unique == [\"$url/v1\"]"
claim "models that the key may not use are left out" is '.provider["pi-anthropic"].models | keys == ["anthropic/claude-opus-5-6"]'
claim "private models are in a provider of their own" is '.provider["pi-private"].models | keys == ["deepseek-private", "glm-private", "kimi-private"]'
claim "the everyday model is the default, and sharing is off" is '.model == "pi-everyday/deepseek-everyday" and .share == "disabled"'
claim "a list stays a list" is '.provider["pi-everyday"].models["deepseek-everyday"].modalities.output == ["text"]'
[[ "$with" != bash ]] || claim "only you can read the key" test "$(ls -l "$dir/litellm-key" | cut -c1-10)" = -rw-------
run "" "$url/v1/"
claim "a second run keeps the key and accepts /v1" is "[.provider[].options.baseURL] | unique == [\"$url/v1\"]"
run sk-everyday
claim "a provider that is gone from the key goes" is '.enabled_providers == ["pi-everyday"] and (.provider | keys == ["pi-everyday"])'
run sk-private
claim "without the everyday model, another is the default" is '.model == "pi-private/kimi-private" and .enabled_providers == ["pi-private"]'

mine='{"theme": "x", "model": "mine/a", "small_model": "mine/b", "disabled_providers": ["pi-openai", "zen"], "provider": {"mine": {"models": {"a": {}}}}, "permission": {"bash": {"*": "ask"}}}'
start mine; mkdir -p "$dir"; echo "$mine" > "$file"; run sk-all
claim "other settings stay" is '.theme == "x" and .permission.bash["*"] == "ask" and .provider.mine.models.a == {}'
claim "but only the Pi gets code" is '(.enabled_providers | index("mine") | not) and .model == "pi-everyday/deepseek-everyday" and (has("small_model") | not)'
claim "the Pi is not disabled" is '.disabled_providers == ["zen"]'
claim "the old file is saved" bash -c "jq -e '.small_model == \"mine/b\"' '$file'.before-*"
start keep; mkdir -p "$dir"; echo "$mine" > "$file"; run sk-all "$url" keep
claim "keeping providers keeps the model too" is '.model == "mine/a" and (has("enabled_providers") | not) and (.provider | length == 5)'
claim "but not a small model, which gets the start of each chat" is 'has("small_model") | not'
run sk-all; run sk-private "$url" keep
claim "keeping providers undoes an earlier run without it" is '(has("enabled_providers") | not) and .provider.mine and .model == "pi-private/kimi-private"'
start agents; mkdir -p "$dir"; echo '{"agent": {"a": {"model": "mine/a"}}}' > "$file"; run sk-all
claim "agents of your own are pointed out" test "$(grep -c "look them through" <<<"$out")" = 1

start refused; mkdir -p "$dir"
same() { [[ "$(cat "$file")" == "$before" && ! -e "$dir/litellm-key" ]]; }
before='{"providers": {}}'; echo "$before" > "$file"; run sk-all
claim "version 2's own format is refused" stopped "OpenCode 2's own format"; claim "and nothing changed" same
before='{ "a": nonsense'; echo "$before" > "$file"; run sk-all
claim "a broken file is refused" stopped "comments or an error"; claim "and nothing changed" same
run sk-wrong; claim "a wrong key is refused" stopped "does not accept this key"; claim "and nothing changed" same
run sk-none; claim "a key without models is refused" stopped "gives no model"; claim "and nothing changed" same
run ""; claim "no key is refused" stopped "no key given"
run sk-all http://127.0.0.1:9; claim "no answer is explained" stopped "ssh -N -L"; claim "and nothing changed" same
echo '{}' > "$dir/opencode.jsonc"; run sk-all; claim "two files are refused" stopped "both an opencode.json and"

if (( failed )); then echo "test-opencode.sh $with: $failed failed"; exit 1; fi
echo "test-opencode.sh $with: all passed"
