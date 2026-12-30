#!/usr/bin/env bash
# Run the real installer with the published images on this machine, which it
# changes: Docker, /opt/stacks/litellm, /etc and systemd. For a throwaway
# machine only, such as a GitHub runner; it refuses to run without CI=true.
#
#   ci/test-install.sh new    a new stack with Open WebUI
#   ci/test-install.sh move   the first version of this setup, a move that has to
#                             fail and go back, then one that works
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
case "${1:-}" in
  new)
    install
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
  *) echo "usage: test-install.sh new|move" >&2; exit 2 ;;
esac
code=$(curl -sS -m 20 -o /dev/null -w '%{http_code}' http://127.0.0.1:3000/)
[[ "$code" == 200 ]] || fail "the chat page answers $code"
ok "the chat page answers"
echo "test-install.sh $1: all passed"
