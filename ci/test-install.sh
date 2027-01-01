#!/usr/bin/env bash
# Run the real installer with the published images on this machine, which it
# changes: Docker, /opt/stacks/litellm, /etc and systemd. For a throwaway
# machine only, such as a GitHub runner; it refuses to run without CI=true.
#
#   ci/test-install.sh new    a new stack with Open WebUI
#   ci/test-install.sh move   the first version of this setup, a move that has to
#                             fail and go back, then one that works
#   ci/test-install.sh opencode  a stack without OpenCode's settings gets them,
#                             with keys that the providers refuse
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${CI:-}" == true ]] || { echo "this changes the machine; it runs in CI only" >&2; exit 2; }
S=/opt/stacks/litellm
FIRST_VERSION=60d641025306962018884b6293c22a44da7fba35
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }
report() {
  sudo docker ps -a
  local c
  for c in litellm litellm-egress open-webui; do echo "== $c"; sudo docker logs --tail 40 "$c" 2>&1 || true; done
  sudo journalctl -u litellm-update.service -n 60 --no-pager || true
}
trap 'rc=$?; (( rc == 0 )) || report' EXIT
install() { sudo bash deploy/pi-updater/install.sh --yes "$@"; }
master() { sudo cat $S/secrets/litellm/LITELLM_MASTER_KEY; }
api() { # KEY PATH [curl options]
  curl -sS -m 30 -H "Authorization: Bearer $1" -H 'Content-Type: application/json' "http://127.0.0.1:4000$2" "${@:3}"
}
healthy() { # the updater's own check, then its service as the timer starts it
  sudo litellm-update.sh --status || fail "--status reports a problem"
  systemctl is-active --quiet litellm-update.timer || fail "the timer is off"
  sudo systemctl start litellm-update.service || fail "the timer's service failed"
  sudo journalctl -u litellm-update.service -n 20 --no-pager -o cat
}
LAN=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
reachable() { # yes|no: from another "device", in a network namespace of its own behind this machine
  local code
  code=$(sudo ip netns exec device curl -s -m 10 -o /dev/null -w '%{http_code}' "http://$LAN:4000/health/liveliness" || true)
  if [[ "$1" == yes ]]; then [[ "$code" == 200 ]] || fail "another device gets $code from http://$LAN:4000"
  else [[ "$code" == 000 ]] || fail "another device gets $code from http://$LAN:4000, which should be closed"; fi
}
sudo ip netns add device
sudo ip link add dev-host type veth peer name dev-in netns device
sudo ip addr add 10.99.99.1/24 dev dev-host
sudo ip link set dev-host up
sudo ip -n device addr add 10.99.99.2/24 dev dev-in
sudo ip -n device link set dev-in up
sudo ip -n device route add default via 10.99.99.1
case "${1:-}" in
  new)
    install
    reachable yes
    [[ "$(sudo ip netns exec device curl -s -m 10 -o /dev/null -w '%{http_code}' "http://$LAN:4000/v1/models")" == 401 ]] || fail "another device needs no key"
    [[ "$(sudo ip netns exec device curl -s -m 10 -o /dev/null -w '%{http_code}' http://10.99.99.1:4000/health/liveliness || true)" == 000 ]] || fail "LiteLLM answers at an address other than $LAN"
    ok "a new stack answers other devices at $LAN, only there, and only with a key"
    healthy
    ok "a new stack installs from the published images"
    ;;
  move)
    old=$(mktemp -d)
    git archive "$FIRST_VERSION" | tar -x -C "$old"
    # notify: stay on the release it was made with, so that the move changes the database too.
    sudo bash "$old/deploy/pi-updater/install.sh" --yes --mode notify
    key=$(api "$(master)" /key/generate -d '{"key_alias": "made-before", "max_budget": 3}' | jq -er .key)
    keeps() {
      [[ "$(api "$(master)" "/key/info?key=$key" | jq -r '.info | "\(.key_alias) \(.max_budget)"')" == "made-before 3"* ]] || fail "$1: the key made before is gone"
      [[ "$(api "$key" /v1/models -o /dev/null -w '%{http_code}')" == 200 ]] || fail "$1: the key made before doesn't work"
      ok "$1: the key and budget made before still work"
    }
    keeps "first version"

    echo 'not a host!' | sudo tee $S/egress-allow.txt >/dev/null
    ! install || fail "a move with a proxy that can't start did not fail"
    sudo grep -q 'image: ghcr.io/berriai/litellm@' $S/compose.yaml || fail "the old compose.yaml is not back"
    sudo test ! -e $S/before-egress || fail "before-egress is left after going back"
    for (( i = 0; i < 60; i++ )); do
      if curl -fsS -m 5 http://127.0.0.1:4000/health/readiness >/dev/null 2>&1; then break; fi
      sleep 5
    done
    keeps "after a failed move"
    sudo rm $S/egress-allow.txt

    install --webui
    sudo grep -q 'image: ghcr.io/benheise/hardened-litellm@' $S/compose.yaml || fail "compose.yaml does not run the hardened image"
    keeps "after the move"
    healthy
    install
    ok "the first version moves to this one, with Open WebUI, and the installer can run again"
    ;;
  opencode)
    install --local-only
    reachable no
    ok "--local-only keeps LiteLLM to this machine"
    install --lan
    reachable yes
    install
    reachable yes
    install --local-only
    reachable no
    # As a stack whose compose.yaml has no line for it, and a port that is taken.
    sudo sed -i '/LITELLM_LAN_IP/d' $S/compose.yaml
    before=$(sudo sha256sum $S/compose.yaml $S/.env)
    python3 -m http.server 4000 --bind "$LAN" >/dev/null 2>&1 & taken=$!
    sleep 2
    ! install --lan || fail "--lan on a port that is taken did not fail"
    kill $taken
    [[ "$(sudo sha256sum $S/compose.yaml $S/.env)" == "$before" ]] || fail "a failed --lan did not put the old files back"
    for (( i = 0; i < 24; i++ )); do
      code=$(api "$(master)" /v1/models -o /dev/null -w '%{http_code}' || true)
      [[ "$code" != 200 ]] || break
      sleep 5
    done
    [[ "$code" == 200 ]] || fail "LiteLLM does not work after a failed --lan"
    sudo cp -p $S/compose.yaml /tmp/compose.yaml.ours
    sudo sed -i 's|- "127.0.0.1:4000:4000"|- "4000:4000"|' $S/compose.yaml
    ! install --local-only || fail "--local-only reported success on a port that is open everywhere"
    sudo cp -p /tmp/compose.yaml.ours $S/compose.yaml
    install --lan
    reachable yes
    # A boot before the network is there: the address is missing.
    sudo ip link add late type dummy
    sudo ip addr add 10.98.0.1/24 dev late
    sudo ip link set late up
    install --lan-ip 10.98.0.1
    sudo ip link del late
    sudo systemctl restart docker
    for (( i = 0; i < 60; i++ )); do
      if curl -fsS -m 5 http://127.0.0.1:4000/health/readiness >/dev/null 2>&1; then break; fi
      sleep 5
    done
    (( i < 60 )) || fail "LiteLLM does not start while the network address is missing"
    install --lan
    reachable yes
    ok "LiteLLM starts before the network does, and --lan repairs a changed address"
    ok "an existing stack is opened to the network and closed again, and goes back when that fails"
    # As a stack from before: without the Tinfoil proxy and the new models.
    sudo sed -i '/^  tinfoil:/,/^  db:/{/^  db:/!d}; s/,tinfoil$//; /AIOHTTP_TTL/d; /sysctls:/,+1d' $S/compose.yaml
    sudo sed -i '/# >>> opencode/,/# <<< opencode/d; /# >>> glm/,/# <<< glm/d' $S/config.yaml
    sudo sed -i '/deepinfra/d; /tinfoil/d' $S/egress-allow.txt
    ! sudo cat $S/compose.yaml $S/config.yaml $S/egress-allow.txt | grep -v '^ *#' | grep -iE 'tinfoil|deepinfra' || fail "the old stack is not old"
    sudo docker compose -p litellm -f $S/compose.yaml up -d --force-recreate egress litellm
    ! install --opencode || fail "OpenCode was set up without a provider key"
    for k in DEEPINFRA TINFOIL ANTHROPIC; do echo not-a-key | sudo bash deploy/pi-updater/install.sh --set-key ${k}_API_KEY; done

    files() { sudo sha256sum $S/compose.yaml $S/config.yaml $S/egress-allow.txt; }
    before=$(files)
    sudo cp -p $S/config.yaml /tmp/config.yaml.ours
    printf 'router_settings:\n  fallbacks: [{"*": ["anthropic/claude-haiku-5-5"]}]\n' | sudo tee -a $S/config.yaml >/dev/null
    ! install --opencode || fail "a fallback for private models was accepted"
    sudo cp -p /tmp/config.yaml.ours $S/config.yaml
    [[ "$(files)" == "$before" ]] || fail "a refused run changed the stack"
    ok "a fallback that would send private prompts elsewhere is refused"

    install --opencode & run=$!
    for (( i = 0; i < 900; i++ )); do
      if sudo test -e $S/before-opencode/compose.yaml; then break; fi
      kill -0 $run 2>/dev/null || break
      sleep 0.2
    done
    sudo test -e $S/before-opencode/compose.yaml || fail "the run to stop ended too early"
    sleep 3
    sudo pkill -TERM -o -f '^bash deploy/pi-updater/install.sh --yes --opencode'
    ! wait $run || fail "a stopped run reported success"
    [[ "$(files)" == "$before" ]] || fail "a stopped run did not put the old files back"
    sudo test ! -e $S/before-opencode || fail "before-opencode is left after going back"
    [[ "$(api "$(master)" /v1/models -o /dev/null -w '%{http_code}')" == 200 ]] || fail "LiteLLM does not work after going back"
    ok "a run that is stopped halfway puts the old settings back"

    out=$(install --opencode 2>&1) || { echo "$out"; fail "--opencode failed"; }
    echo "$out"
    for p in DeepInfra Anthropic; do
      grep -Eq "$p does not answer .*: 401" <<<"$out" || fail "the request did not reach $p, which has to refuse the key"
    done
    key=$(sudo cat $S/secrets/opencode/LITELLM_KEY)
    want='["anthropic/claude-haiku-5-5","anthropic/claude-opus-5-6","anthropic/claude-sonnet-5-6","deepseek-everyday"'
    if sudo docker inspect litellm-tinfoil >/dev/null 2>&1; then
      want+=',"deepseek-private","glm-everyday","glm-private","kimi-private"'
      grep -Eq "Tinfoil does not answer .*: 401" <<<"$out" || fail "the request did not reach Tinfoil, which has to refuse the key"
      sudo litellm-update.sh --tinfoil --status || fail "the Tinfoil proxy does not work"
      got=$(api "$(sudo cat $S/secrets/opencode/LITELLM_KEY_PRIVATE)" /v1/models | jq -c '[.data[].id] | sort')
      [[ "$got" == '["deepseek-private","glm-private","kimi-private"]' ]] || fail "the private key gives $got"
    else
      grep -q "no release of the Tinfoil proxy" <<<"$out" || fail "the Tinfoil proxy does not run"
      want+=',"glm-everyday"'
      echo "SKIP  the Tinfoil proxy and the private key: no image is published yet"
    fi
    got=$(api "$key" /v1/models | jq -c '[.data[].id] | sort')
    [[ "$got" == "$want]" ]] || fail "OpenCode's key gives $got"
    ok "OpenCode's key gives the models of the providers with a key"
    [[ "$(api "$key" /key/list -o /dev/null -w '%{http_code}')" != 200 ]] || fail "OpenCode's key can manage keys"
    api "$(master)" /key/update -d "{\"key\": \"$key\", \"max_budget\": 7}" >/dev/null
    sudo rm $S/secrets/litellm/ANTHROPIC_API_KEY
    # As a stack that was set up for OpenCode before GLM came.
    sudo sed -i '/# >>> glm/,/# <<< glm/d' $S/config.yaml
    install --opencode
    [[ "$(sudo grep -c 'model_name: glm-' $S/config.yaml)" == 2 ]] || fail "GLM was not added to an older setup"
    [[ "$(sudo cat $S/secrets/opencode/LITELLM_KEY)" == "$key" ]] || fail "a second run made another key"
    [[ "$(api "$(master)" "/key/info?key=$key" | jq -r .info.max_budget)" == 7* ]] || fail "a second run changed the budget"
    ! grep -q anthropic <<<"$(api "$key" /v1/models)" || fail "a second run kept a provider without a key"
    [[ "$(sudo grep -c 'model_name: deepseek-everyday' $S/config.yaml) $(sudo grep -c '^  tinfoil:' $S/compose.yaml) $(sudo grep -c tcp_syn_retries $S/compose.yaml) $(sudo grep -c AIOHTTP_TTL $S/compose.yaml) $(sudo grep -c api.deepinfra.com $S/egress-allow.txt)" == "1 1 1 1 1" ]] || fail "a second run added things twice"
    ok "a second run keeps the key and its budget, and updates its models"
    echo "$key" | bash deploy/opencode/setup.sh
    [[ "$(jq -r .model ~/.config/opencode/opencode.json)" == pi-everyday/deepseek-everyday ]] || fail "OpenCode's setup script did not write its settings"
    healthy
    ok "an existing stack is set up for OpenCode"
    ;;
  *) echo "usage: test-install.sh new|move|opencode" >&2; exit 2 ;;
esac
code=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/)
[[ "$code" == 200 ]] || fail "the chat page answers $code"
ok "the chat page answers"
echo "test-install.sh $1: all passed"
