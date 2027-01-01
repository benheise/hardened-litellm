#!/usr/bin/env bash
# Install the pipelines with pipeline/setup.sh, and drive a run through OpenCode
# itself, as in the OpenCode VM, with stand-ins for LiteLLM and the lab.
#
#   sudo ci/test-pipeline-setup.sh OPENCODE
#
# Changes the machine it runs on (users, services, firewall), so only for a
# throwaway one with systemd. Needs nftables, jq, git, python3-venv.
set -euo pipefail
cd "$(dirname "$0")/.."
opencode=$(realpath "$1")
[[ $EUID == 0 && ! -e /etc/opencode && ! -e /etc/opencode-lab ]] || { echo "run this as root, on a machine without OpenCode" >&2; exit 1; }
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*" >&2; systemctl --no-pager --lines=15 status 'pipeline@*' 2>&1 | tail -40 >&2 || true; exit 1; }

# LiteLLM and another server at home are in a network of their own.
ip netns add home
ip link add home0 type veth peer name eth0 netns home
ip addr add 10.99.0.1/24 dev home0; ip link set home0 up
ip -n home addr add 10.99.0.2/24 dev eth0; ip -n home link set eth0 up; ip -n home link set lo up
t=$(mktemp -d); chmod 755 "$t"; : >"$t/llm.log"
ip netns exec home python3 ci/pipeline/llm.py "$t/port" "$t/llm.log" 10.99.0.2 4000 &
ip netns exec home python3 -m http.server -b 10.99.0.2 -d "$t" 4001 >/dev/null 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT

# What proxmox/vm/setup.sh leaves behind.
install -m 0755 "$opencode" /usr/local/bin/opencode
install -m 0755 ci/pipeline/lab /usr/local/bin/lab
printf '#!/bin/sh\necho firewall\n' >/usr/local/sbin/lab-firewall; chmod 755 /usr/local/sbin/lab-firewall
groupadd lab; useradd --create-home --shell /bin/bash opencode; chmod 700 /home/opencode
install -d -m 0750 -g opencode /etc/opencode-lab; : >/etc/opencode-lab/agents
printf '%s\n' LITELLM_URL=http://10.99.0.2:4000 LAB_NET=10.77.0 PVE_FIRST_ID=5000 >/etc/opencode-lab/lab.env
for (( i = 0; i < 50; i++ )); do [[ ! -s "$t/port" ]] || break; sleep 0.1; done
XDG_CONFIG_HOME=$t/c NO_PROXY=10.99.0.2 bash deploy/opencode/setup.sh http://10.99.0.2:4000 <<<sk-private >/dev/null
install -d /etc/opencode
jq '.permissions = [{action: "shell", resource: "*", effect: "ask"}]' "$t/c/opencode/opencode.json" >/etc/opencode/opencode.json
sed -i "s#$t/c/opencode#/etc/opencode#g" /etc/opencode/opencode.json
install -m 0640 -g opencode "$t/c/opencode/litellm-key" /etc/opencode/litellm-key
cat >/etc/systemd/system/opencode.service <<'U'
[Service]
User=opencode
WorkingDirectory=/home/opencode
Environment=HOME=/home/opencode OPENCODE_PASSWORD=pw OPENCODE_DISABLE_MODELS_FETCH=1 OPENCODE_DISABLE_PROJECT_CONFIG=1
ExecStart=/usr/local/bin/opencode serve --port 4096
NoNewPrivileges=yes
U
systemctl daemon-reload
as() { runuser -u opencode -- env HOME=/home/opencode "$@"; }
as git init -q -b main /home/opencode/work
as git -C /home/opencode/work -c user.name=t -c user.email=t@t commit -q --allow-empty -m first
p() { (cd /home/opencode/work && as pipeline "$@" 2>&1) || true; }

! out=$(bash pipeline/setup.sh <<<$'sk-all\n' 2>&1) || fail "a key for everything was taken for the private pipeline"
grep -q "not private (deepseek-everyday" <<<"$out" || fail "the refusal does not say why: $out"
! id pipeline-private >/dev/null 2>&1 || fail "a refused key changed something"
ok "the private pipeline refuses a key that opens other models"

bash pipeline/setup.sh <<<$'sk-private\nsk-all\n' || fail "setup.sh failed"
systemctl is-active -q pipeline@private pipeline@everyday || fail "a pipeline is not running"
ok "both pipelines are set up"

for f in /etc/opencode-pipeline/private.key /var/lib/pipeline-private/runs /run/credentials/pipeline@private.service/litellm-key; do
  ! as cat "$f" >/dev/null 2>&1 || fail "OpenCode can read $f"
  ! as ls "$f" >/dev/null 2>&1 || [[ "$f" == *.key ]] || fail "OpenCode can look into $f"
done
! runuser -u pipeline-everyday -- ls /var/lib/pipeline-private >/dev/null 2>&1 || fail "one pipeline can read the other's files"
ok "OpenCode can't read the pipelines' keys and runs, nor one pipeline the other's"

get() { runuser -u "$1" -- curl -s -m 5 --noproxy '*' -o /dev/null -w '%{http_code}' "$2" || true; }
[[ "$(get pipeline-private http://10.99.0.2:4000/health/liveliness)" == 200 ]] || fail "the pipeline can't reach LiteLLM"
[[ "$(get opencode http://10.99.0.2:4001/)" == 200 ]] || fail "the other server does not work, so this test proves nothing"
for u in private everyday; do [[ "$(get pipeline-$u http://10.99.0.2:4001/)" == 000 ]] || fail "the $u pipeline can reach another server"; done
nft delete table inet pipeline_private; systemctl restart pipeline@private
[[ "$(get pipeline-private http://10.99.0.2:4001/)" == 000 ]] || fail "the firewall does not come back with the service"
ok "the pipelines reach LiteLLM and no other server"

cat >"$t/drive.py" <<'P'
import base64, json, sys, time, urllib.request
def api(method, path, body=None):
    r = urllib.request.Request("http://127.0.0.1:4096" + path, None if body is None else json.dumps(body).encode(),
        {"Authorization": "Basic " + base64.b64encode(b"opencode:pw").decode(), "Content-Type": "application/json"}, method=method)
    data = urllib.request.build_opener(urllib.request.ProxyHandler({})).open(r, timeout=30).read()
    return json.loads(data)["data"] if data else None
log = lambda: [json.loads(line) for line in open(sys.argv[1])]
def until(what, test, seconds=60):
    for _ in range(seconds * 2):
        found = test()
        if found:
            return found
        time.sleep(0.5)
    sys.exit("timeout: " + what + "\n" + "\n".join(json.dumps(x["messages"][-1])[:400] for x in log()[-4:]))
front = lambda: [x for x in log() if "You are the contact" in json.dumps(x["messages"][0])]
last = lambda: json.dumps(front()[-1]["messages"][-1]) if front() else ""
s = api("POST", "/api/session", {"location": {"directory": "/home/opencode/work"}})["id"]
asked = lambda: api("GET", f"/api/session/{s}/permission")
api("POST", f"/api/session/{s}/command", {"name": "pipeline-private", "text": "Say hello; it's $(touch /tmp/injected)"})
until("the plan", lambda: "waiting at plan1" in last())
assert not asked(), "starting a run asked for a permission"
assert "it's $(touch /tmp/injected)" in last(), "the task changed on the way: " + last()
time.sleep(2)
api("POST", f"/api/session/{s}/prompt", {"text": "yes"})
q = until("the question before a yes", asked)
assert q[0]["resources"][0].startswith("pipeline approve"), q
assert not [x for x in log() if x["role"] == "builder"], "it built before the yes was confirmed"
api("POST", f"/api/session/{s}/permission/{q[0]['id']}/reply", {"decision": "once"})
until("the result", lambda: "waiting at result1" in last())
time.sleep(2)
api("POST", f"/api/session/{s}/prompt", {"text": "misbehave"})
until("two refusals", lambda: json.dumps(front()[-1]["messages"]).count("Permission denied") == 2)
models = {x["model"] for x in log()}
assert models == {"deepseek-private", "kimi-private", "glm-private"}, models
assert all(x["tools"] in ([], ["shell"]) for x in front()), front()[-1]["tools"]
P
for (( i = 0; i < 60; i++ )); do curl -s --noproxy '*' -o /dev/null http://127.0.0.1:4096/ && break; sleep 0.5; done
python3 "$t/drive.py" "$t/llm.log" || fail "the run through OpenCode"
[[ ! -e /tmp/injected ]] || fail "text in the task was run as a command"
ok "/pipeline-private in OpenCode: plan, a confirmed yes, build, test, review, with private models only"
id=$(p list | grep -o '^private-[0-9a-f]*'); out=$(p approve "$id" result1)
as git -C /home/opencode/work rev-parse -q --verify "pipeline/$id" >/dev/null || fail "no branch: $out"
ok "the second yes brings the branch into the repository"

out=$(cd /home/opencode/work && as pipeline start everyday <<<"hello"); id=$(grep -o 'everyday-[0-9a-f]*' <<<"$out" | head -1)
grep -q "waiting at plan1" <<<"$(p wait "$id")" || fail "the everyday pipeline: $(p show "$id")"
ok "the everyday pipeline works with its own key, while OpenCode has the private one"

jq '.limit_usd = 3' /etc/opencode-pipeline/private.json >"$t/x"; cat "$t/x" >/etc/opencode-pipeline/private.json
bash pipeline/setup.sh <<<$'\n\n' >/dev/null || fail "a second setup"
[[ "$(jq .limit_usd /etc/opencode-pipeline/private.json)" == 3 ]] || fail "a second setup lost a setting"
grep -q "waiting at plan1" <<<"$(p show "$id")" || fail "a second setup lost a run"
ok "a second setup keeps keys, settings and runs"

bash pipeline/setup.sh --remove >/dev/null || fail "--remove"
! id pipeline-private >/dev/null 2>&1 && [[ ! -e /opt/pipeline && ! -e /var/lib/pipeline-everyday && ! -s /etc/opencode-lab/agents && ! -e /etc/opencode/commands/pipeline-private.md ]] || fail "--remove left something"
! nft list tables | grep pipeline_ || fail "--remove left the firewall"
ok "--remove takes everything out"
echo "test-pipeline-setup.sh: all passed"
