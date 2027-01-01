#!/usr/bin/env bash
# Add the coding pipelines to the OpenCode VM (proxmox/README.md). Run it there,
# and again after a "git pull" or to change a key:
#
#   sudo bash pipeline/setup.sh
#   sudo bash pipeline/setup.sh --remove     take them out again, with their runs
#
# Asks for a LiteLLM key for each pipeline, from "install.sh --opencode" on the
# Pi: LITELLM_KEY_PRIVATE for the private one, LITELLM_KEY for the everyday one.
# Without a key, or without the models it needs, a pipeline is left out.
#
# Each pipeline is a service with a Linux user of its own (pipeline-private,
# pipeline-everyday), which holds only its own key and reaches only LiteLLM and
# the lab. Models and limits: /etc/opencode-pipeline/*.json.
set -euo pipefail
umask 022
here=$(cd "$(dirname "$0")" && pwd)
template=$here/../deploy/opencode/opencode.json
conf=/etc/opencode-pipeline
labconf=/etc/opencode-lab
die() { printf 'STOPPED: %s\n' "$*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }
[[ $EUID == 0 ]] || die "run this with sudo"

if [[ "${1:-}" == --remove ]]; then
  for name in private everyday; do
    systemctl stop "pipeline@$name" 2>/dev/null || true
    if [[ -e "/var/lib/pipeline-$name/lab-changing" ]]; then
      systemctl start "pipeline@$name" || true
      die "the $name pipeline still has a test VM. It is being deleted now; run this again in a few minutes. If that doesn't help, see: lab list (journalctl -u pipeline@$name)."
    fi
    systemctl disable -q "pipeline@$name" 2>/dev/null || true
    nft delete table inet "pipeline_$name" 2>/dev/null || true
    rm -f "/etc/opencode/agents/pipeline-$name.md" "/etc/opencode/commands/pipeline-$name.md"
    sed -i "/^pipeline-$name\$/d" "$labconf/agents"
    ! id "pipeline-$name" >/dev/null 2>&1 || userdel "pipeline-$name"
    rm -rf "/var/lib/pipeline-$name"
  done
  rm -rf "$conf" /opt/pipeline /usr/local/bin/pipeline /usr/local/sbin/pipeline-firewall /etc/systemd/system/pipeline@.service
  systemctl daemon-reload
  lab-firewall >/dev/null
  systemctl restart opencode
  echo "The pipelines are gone. Branches they made are still in your repositories."
  exit 0
fi
(( ! $# )) || { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2; }

[[ -s "$labconf/lab.env" && -x /usr/local/bin/opencode && -x /usr/local/bin/lab ]] || die "this is not the OpenCode VM. Set that up first: proxmox/README.md"
# shellcheck disable=SC1091
. "$labconf/lab.env"
[[ -S /run/opencode-lab.sock || -e /usr/local/lib/opencode-lab ]] || die "the lab in this VM is from an older version. First: sudo bash proxmox/vm/setup.sh"
[[ -n "${LITELLM_URL:-}" ]] || die "OpenCode is not connected to LiteLLM yet. First: sudo bash proxmox/vm/setup.sh --litellm http://192.168.1.2:4000"

new=$(mktemp -d)
trap 'rm -rf "$new"' EXIT

say "Checking the keys with $LITELLM_URL"
names=()
for name in private everyday; do
  case "$name" in private) which=LITELLM_KEY_PRIVATE ;; *) which=LITELLM_KEY ;; esac
  have="Enter leaves it out"
  [[ ! -s "$conf/$name.key" ]] || have="Enter keeps the one it has"
  key=""
  if [[ -t 0 ]]; then
    read -rsp "$which, for the $name pipeline, not shown ($have): " key || key=""
    echo
  else IFS= read -r key || true; fi
  key=$(printf %s "$key" | tr -d '[:space:]')
  [[ -n "$key" ]] || key=$(cat "$conf/$name.key" 2>/dev/null || true)
  [[ -n "$key" ]] || { echo "The $name pipeline is left out."; continue; }
  # Through a pipe, so that the key is on no command line.
  answer=$(printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -sS -m 20 --noproxy "$(sed -E 's#^[a-z]+://([^/:]+).*#\1#' <<<"$LITELLM_URL")" -K - -w '\n%{http_code}' "$LITELLM_URL/v1/models") || die "can't reach LiteLLM. Nothing was changed."
  [[ "${answer##*$'\n'}" == 200 ]] || die "LiteLLM does not accept the key for the $name pipeline (status ${answer##*$'\n'}). Nothing was changed."
  ids=$(jq -c '[.data[].id]' <<<"${answer%$'\n'*}")
  if [[ "$name" == private ]]; then
    others=$(jq -r --argjson ids "$ids" '(.provider["pi-private"].models | keys) as $p | [$ids[] | select(. as $i | $p | index($i) | not)] | .[:3] | join(", ")' "$template")
    [[ -z "$others" ]] || die "this key also opens models that are not private ($others), so LiteLLM would not hold the private pipeline to Tinfoil. Use LITELLM_KEY_PRIVATE. Nothing was changed."
  fi
  # The defaults, then what you changed in the file here, then what this VM and key give.
  old=$(cat "$conf/$name.json" 2>/dev/null || echo '{}')
  case "$name" in private) addresses='[150, 174]' ;; *) addresses='[175, 199]' ;; esac
  jq --arg n "$name" --argjson old "$old" --argjson ids "$ids" --slurpfile t "$template" --arg url "$LITELLM_URL" --argjson first "$PVE_FIRST_ID" --argjson a "$addresses" '
    .[$n] + $old + {litellm: $url, first_id: $first, addresses: $a,
      provider: ($t[0].provider | with_entries(.value.models |= with_entries(select(.key as $k | $ids | index($k))) | select(.value.models | length > 0)))}' "$here/pipelines.json" >"$new/$name.json"
  missing=$(jq -r '. as $c | [.scout, .plan, .build, .review | select(. != null) | select((split("/") as [$p, $m] | $c.provider[$p].models[(split("/")[1:] | join("/"))]) == null)] | unique | join(", ")' "$new/$name.json")
  if [[ -n "$missing" ]]; then
    echo "The $name pipeline is left out: this key does not open $missing. On the Pi, update and run: sudo bash deploy/pi-updater/install.sh --opencode"
    continue
  fi
  # The OpenCode you talk to passes your words on, so its model has to fit too.
  front=$(jq -r --arg n "$name" '[if $n == "everyday" then "pi-everyday/deepseek-everyday" else empty end, "pi-private/deepseek-private"] as $w | . as $c | [$w[] | select(split("/") as [$p, $m] | $c.provider[$p].models[$m] != null)][0] // ""' /etc/opencode/opencode.json)
  if [[ -z "$front" ]]; then
    echo "The $name pipeline is left out: the OpenCode in this VM has no model for it. Run proxmox/vm/setup.sh --litellm $LITELLM_URL again with a key that has."
    continue
  fi
  case "$name" in private) about="Plan, build, test and review a change, with every model on Tinfoil" ;; *) about="Plan, build, test and review a change, with the cheaper models on DeepInfra" ;; esac
  for f in agent command; do sed "s#NAME#$name#g; s#MODEL#$front#g; s#DESCRIPTION#$about#g" "$here/$f.md" >"$new/$name.$f.md"; done
  printf %s "$key" >"$new/$name.key"
  names+=("$name")
done
(( ${#names[@]} )) || die "no pipeline can be set up. Nothing was changed."

say "Installing LangGraph"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
python3 -c 'import ensurepip' 2>/dev/null || { apt-get -qq -o DPkg::Lock::Timeout=300 update; apt-get -qq -y -o DPkg::Lock::Timeout=300 install python3-venv >/dev/null; }
install -d /opt/pipeline/prompts
venv=/opt/pipeline/venv-$( (python3 --version; cat "$here/requirements.txt") | sha256sum | cut -c1-12)
if [[ ! -e "$venv/complete" ]]; then
  rm -rf "$venv"
  python3 -m venv "$venv"
  # Exactly the files in requirements.txt, and no code that runs at install time.
  "$venv/bin/pip" -q --disable-pip-version-check install --require-hashes --only-binary :all: -r "$here/requirements.txt"
  touch "$venv/complete"
fi
ln -sfn "$venv" /opt/pipeline/venv
for v in /opt/pipeline/venv-*; do [[ "$v" == "$venv" ]] || rm -rf "$v"; done
install -m 0644 "$here/runner.py" /opt/pipeline/runner.py
install -m 0644 "$here"/prompts/*.md /opt/pipeline/prompts/
install -m 0755 "$here/pipeline" /usr/local/bin/pipeline
install -m 0755 "$here/vm/pipeline-firewall" /usr/local/sbin/pipeline-firewall
install -m 0644 "$here/vm/pipeline@.service" /etc/systemd/system/
systemctl daemon-reload

install -d -m 0755 "$conf" /etc/opencode/agents /etc/opencode/commands
# The services can't look up names, so LiteLLM's address is written down. Run
# this again if it changes.
host=${LITELLM_URL#*://}; host=${host%%[:/]*}
{
  echo "127.0.0.1 localhost"
  if [[ ! "$host" =~ ^[0-9.]+$ ]]; then
    ip=$(getent ahostsv4 "$host" | awk 'NR == 1 {print $1}')
    [[ -n "$ip" ]] || die "can't find the address of $host"
    echo "$ip $host"
  fi
} >"$conf/hosts.new"
mv "$conf/hosts.new" "$conf/hosts"
for name in "${names[@]}"; do
  say "Setting up the $name pipeline"
  user=pipeline-$name home=/var/lib/pipeline-$name
  id "$user" >/dev/null 2>&1 || useradd --system --home-dir "$home" --no-create-home --shell /usr/sbin/nologin --gid opencode "$user"
  systemctl stop "pipeline@$name" 2>/dev/null || true
  install -m 0644 "$new/$name.json" "$conf/$name.json"
  install -m 0600 "$new/$name.key" "$conf/$name.key"
  install -d -m 0700 -o "$user" -g opencode "$home"
  as() { runuser -u "$user" -- env HOME="$home" PATH=/usr/local/bin:/usr/bin:/bin "$@"; }
  # Its own list of lab VMs: `lab` keeps each user to the VMs on their list.
  usermod -aG lab "$user"
  touch "$labconf/agents"; chmod 644 "$labconf/agents"
  grep -qxF "$user" "$labconf/agents" || echo "$user" >>"$labconf/agents"
  as mkdir -p -m 0700 "$home/lab"
  as test -s "$home/lab/vms.auto.tfvars.json" || echo '{"vms": {}}' | as sh -c 'cat >"$1"' _ "$home/lab/vms.auto.tfvars.json"
  install -m 0644 "$new/$name.agent.md" "/etc/opencode/agents/pipeline-$name.md"
  install -m 0644 "$new/$name.command.md" "/etc/opencode/commands/pipeline-$name.md"
  lab-firewall >/dev/null # takes its list of users from the file above
  as lab list >/dev/null || die "the $name pipeline can't use the lab; the message is above."
  systemctl enable -q "pipeline@$name"
  systemctl start "pipeline@$name"
  for (( i = 0; ; i++ )); do
    [[ ! -S "/run/pipeline-$name/sock" ]] || break
    (( i < 30 )) || die "the $name pipeline does not start. See: journalctl -u pipeline@$name"
    sleep 1
  done
  jq -r '"Reads first: \(.scout // "nobody")\nPlans: \(.plan)\nBuilds: \(.build)\nReviews: \(.review)\nAt most \(.limit_usd) USD before it asks"' "$conf/$name.json"
done
systemctl restart opencode
say "Done"
echo "In OpenCode, open a folder with a Git repository and type: $(printf '/pipeline-%s  ' "${names[@]}")"
