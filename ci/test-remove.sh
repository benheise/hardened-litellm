#!/usr/bin/env bash
# Run deploy/pi-updater/remove.sh on real installs, next to a stack of someone
# else. Changes the machine like ci/test-install.sh, so it runs in CI only.
#
#   ci/test-remove.sh first    the first version, removed; then a new install
#   ci/test-remove.sh moved    a stack moved to the hardened image: only leftovers
#                              go; then all of it with --all
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${CI:-}" == true ]] || { echo "this changes the machine; it runs in CI only" >&2; exit 2; }
S=/opt/stacks/litellm
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }
report() { sudo docker ps -a; sudo docker volume ls; sudo ls -la $S || true; sudo docker logs --tail 30 litellm 2>&1 || true; }
trap 'rc=$?; (( rc == 0 )) || report' EXIT
remove() { sudo bash deploy/pi-updater/remove.sh "$@"; }
state() { sudo docker ps -aq --no-trunc | sort; sudo docker volume ls -q | sort; sudo docker image ls -q | sort; sudo find $S /etc/litellm* /var/lib/litellm-updater -type f ! -name lock | sort; }
gone() {
  local p
  for p in $S /etc/litellm-updater.env /usr/local/sbin/litellm-update.sh /usr/local/lib/litellm /var/lib/litellm-updater \
    /etc/sysctl.d/90-litellm-lan.conf    /etc/systemd/system/litellm-update.service /etc/systemd/system/litellm-update.timer; do
    sudo test ! -e "$p" || fail "$p is left"
  done
  [[ -z "$(sudo docker ps -aq --filter label=com.docker.compose.project=litellm)$(sudo docker volume ls -q --filter name=litellm_)" ]] || fail "containers or data are left"
  ! sudo docker network ls --format '{{.Name}}' | grep -E '^(litellm.*|egress|webui)$' >/dev/null || fail "networks are left"
  ! sudo docker image ls --format '{{.Repository}}' | grep -E 'berriai/litellm|benheise' >/dev/null || fail "images are left"
  ! systemctl cat litellm-update.timer >/dev/null 2>&1 || fail "the timer is left"
  ok "nothing of the stack is left"
}
neighbour() { # its container runs, its data is there, cosign too
  [[ "$(sudo docker exec neighbour cat /data/x)" == mine ]] || fail "the other stack was touched"
  sudo test -e /opt/stacks/other/compose.yaml && command -v cosign >/dev/null || fail "something that others use is gone"
  ok "the other stack is untouched"
}
saved() {
  local d
  d=$(sudo find /root -maxdepth 1 -name 'litellm-removed-*' | sort | tail -1)
  sudo test -s "$d/litellm.dump" || fail "no saved database"
  sudo tar -tzf "$d/settings-and-keys.tar.gz" | grep secrets/litellm/LITELLM_SALT_KEY >/dev/null || fail "the keys are not in the backup"
  [[ "$(sudo stat -c %a "$d")" == 700 ]] || fail "others can read the backup"
  ok "database and keys were saved"
}

sudo mkdir -p /opt/stacks/other
echo 'name: other' | sudo tee /opt/stacks/other/compose.yaml >/dev/null
sudo docker volume create neighbour-data >/dev/null
# It runs the same Postgres image as the stack.
sudo docker run -d --name neighbour -v neighbour-data:/data --entrypoint sh "$(sed -n 's/^ *image: \(postgres@.*\)/\1/p' deploy/stack.yml)" -c 'echo mine >/data/x; sleep 99999' >/dev/null
old=$(mktemp -d)
git archive 60d641025306962018884b6293c22a44da7fba35 | tar -x -C "$old"
sudo bash "$old/deploy/pi-updater/install.sh" --yes --mode notify >/dev/null

case "${1:-}" in
  first)
    before=$(state)
    remove --dry-run
    ! remove </dev/null || fail "it went ahead without an answer"
    sudo docker network connect litellm neighbour
    ! remove --yes || fail "it went ahead with another container on its network"
    sudo docker network disconnect litellm neighbour
    [[ "$(state)" == "$before" ]] || fail "a run that should change nothing did"
    ok "a dry run, a missing answer and a network in use change nothing"
    remove --yes
    saved; gone; neighbour
    ! remove --yes || fail "a second run found something"
    sudo bash deploy/pi-updater/install.sh --yes >/dev/null
    sudo litellm-update.sh --status
    ok "a new install works afterwards"
    ;;
  moved)
    sudo bash deploy/pi-updater/install.sh --yes --webui >/dev/null
    sudo test -d $S/before-egress || fail "the move left nothing to remove"
    running=$(sudo docker ps -q | sort)
    sudo docker stop litellm >/dev/null
    ! remove --yes || fail "it removed the way back from a stack that doesn't work"
    sudo test -d $S/before-egress || fail "the way back is gone"
    sudo docker start litellm >/dev/null
    for (( i = 0; i < 60; i++ )); do if sudo litellm-update.sh --status >/dev/null 2>&1; then break; fi; sleep 3; done
    remove --yes
    sudo test ! -e $S/before-egress || fail "before-egress is left"
    ! sudo docker image ls --format '{{.Repository}}' | grep berriai/litellm >/dev/null || fail "the old image is left"
    [[ "$(sudo docker ps -q | sort)" == "$running" ]] || fail "the hardened stack was touched"
    sudo litellm-update.sh --status
    remove --yes | grep "Nothing is left"
    ok "only the first version's leftovers go; the hardened stack runs on"
    sudo touch $S/my-notes.txt
    remove --yes --all
    sudo test -e $S/my-notes.txt || fail "a file of the user's own was deleted"
    sudo rm -r $S
    saved; gone; neighbour
    sudo sh -c 'tar -tzf /root/litellm-removed-*/open-webui.tar.gz' | grep webui.db >/dev/null || fail "the chats are not in the backup"
    ok "--all removes the hardened stack, and keeps files it doesn't know"
    ;;
  *) echo "usage: test-remove.sh first|moved" >&2; exit 2 ;;
esac
echo "test-remove.sh $1: all passed"
