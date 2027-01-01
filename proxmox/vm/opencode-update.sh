#!/usr/bin/env bash
# Keep OpenCode on the newest 2.x release that is old enough and properly signed.
#
#   opencode-update.sh                  update if there is a newer one
#   opencode-update.sh --dry-run        check only
#   opencode-update.sh --version X.Y.Z  install this one (signature still checked)
#
# Each run takes the newest 2.x of @opencode/cli-linux-x64-baseline on npm that
# is at least MIN_AGE_HOURS old, checks npm's signature over its hash with the
# key below, and the download against that hash. Then it stops OpenCode, saves
# its data, switches, and waits for it to answer. If it doesn't, the old version
# and its data come back, and the release is not tried again. A daily timer runs
# this at night, because a session that is busy then is cut short.
#
# Settings: /etc/opencode-lab/update.env: MIN_AGE_HOURS (72), NOTIFY_URL (ntfy).
set -euo pipefail
umask 022
pkg=@opencode/cli-linux-x64-baseline
registry=https://registry.npmjs.org
# npm's signing key SHA256:DhQ8wR5APBvFHLF/+Tc+AYvPOdTpcIDqOhxsBHRwC7U
npm_keyid=SHA256:DhQ8wR5APBvFHLF/+Tc+AYvPOdTpcIDqOhxsBHRwC7U
npm_key=MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEY6Ya7W++7aUPzvMTrezH6Ycx3c+HOKYCcNGybJZSCJq/fd7Qa8uuAKtdIkUQtQiEKERhAmE5lMMJhP8OkDOa2g==
root=/opt/opencode state=/var/lib/opencode-update
MIN_AGE_HOURS=72 NOTIFY_URL=""
# shellcheck disable=SC1091
[[ ! -f /etc/opencode-lab/update.env ]] || . /etc/opencode-lab/update.env

notify() { echo "$*"; [[ -z "$NOTIFY_URL" ]] || curl -sS -m 20 -o /dev/null -d "OpenCode VM: $*" "$NOTIFY_URL" || true; }
told=0 stopped=0 work=""
die() { told=1; notify "STOPPED: $*" >&2; exit 1; }
finish() {
  local rc=$?
  (( ! stopped )) || systemctl start opencode || true
  (( rc == 0 || told )) || notify "STOPPED: the update failed. See: journalctl -u opencode-update"
  [[ -z "$work" ]] || rm -rf "$work"
}
trap finish EXIT
trap 'exit 1' TERM INT
# OpenCode owns everything in its home and could put links there, so root does
# not read or write in it.
as() { runuser -u opencode -- env -C / HOME=/home/opencode PATH=/usr/bin:/bin "$@"; }
dry=0 want=""
case "${1:-}" in
  "") ;;
  --dry-run) dry=1 ;;
  --version) want=${2:?which version?} ;;
  *) sed -n '2,/^set/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
[[ $EUID == 0 ]] || die "run this with sudo"
mkdir -p "$root" "$state"
exec 9>"$state/lock"; flock -n 9 || die "another update is running"
work=$(mktemp -d)

current=""
[[ ! -L "$root/current" ]] || current=$(basename "$(readlink "$root/current")")
curl -fsS --retry 3 -m 120 -o "$work/meta" "$registry/${pkg/\//%2f}"
if [[ -z "$want" ]]; then
  want=$(jq -r --argjson age "$MIN_AGE_HOURS" --rawfile skip <(cat "$state/skip" 2>/dev/null || true) '
    . as $m | ($skip | split("\n")) as $s
    | [.versions | keys[] | select(test("^2\\.[0-9]+\\.[0-9]+$"))
       | select(. as $v | $s | index($v) | not)
       | select($m.versions[.].deprecated | not)
       | select(($m.time[.] | sub("\\.[0-9]+Z$"; "Z") | fromdate) < now - $age * 3600)]
    | sort_by(split(".") | map(tonumber)) | last // empty' "$work/meta")
  [[ -n "$want" ]] || { echo "No release to take."; exit 0; }
  if [[ -n "$current" && "$(printf '%s\n' "$want" "$current" | sort -V | tail -n 1)" == "$current" ]]; then
    echo "OpenCode $current is up to date."; exit 0
  fi
fi
[[ "$want" =~ ^2\.[0-9]+\.[0-9]+$ ]] || die "not a 2.x version: $want"
[[ "$want" != "$current" ]] || { echo "OpenCode $want is installed."; exit 0; }

dist=$(jq -c --arg v "$want" '.versions[$v].dist // empty' "$work/meta")
[[ -n "$dist" ]] || die "there is no release $want"
integrity=$(jq -r .integrity <<<"$dist")
[[ "$integrity" =~ ^sha512-[A-Za-z0-9+/=]+$ ]] || die "release $want has no usable hash"
printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$(fold -w 64 <<<"$npm_key")" >"$work/key.pem"
printf '%s' "$pkg@$want:$integrity" >"$work/signed"
ok=0
while read -r sig; do
  base64 -d <<<"$sig" >"$work/sig" 2>/dev/null || continue
  ! openssl dgst -sha256 -verify "$work/key.pem" -signature "$work/sig" "$work/signed" >/dev/null 2>&1 || ok=1
done < <(jq -r --arg id "$npm_keyid" '.signatures[]? | select(.keyid == $id) | .sig' <<<"$dist")
(( ok )) || die "npm's signature on $want does not check out. Nothing was changed."
if (( dry )); then echo "Would update OpenCode ${current:-(none)} to $want."; exit 0; fi

curl -fsS --retry 3 --speed-limit 10000 --speed-time 30 -o "$work/tgz" "$registry/$pkg/-/${pkg#*/}-$want.tgz"
[[ "sha512-$(openssl dgst -sha512 -binary "$work/tgz" | base64 -w 0)" == "$integrity" ]] || die "the download of $want is not what npm signed"
mkdir "$work/out"
tar -xzf "$work/tgz" -C "$work/out" --no-same-owner package/bin/opencode
rm -rf "${root:?}/$want"
install -D -m 0755 "$work/out/package/bin/opencode" "$root/$want/opencode"

point() { ln -sfn "$root/$1" "$root/current.new" && mv -T "$root/current.new" "$root/current"; }
if [[ -z "$current" ]]; then point "$want"; echo "OpenCode $want installed."; exit 0; fi

healthy() {
  local i
  for (( i = 0; i < 30; i++ )); do
    systemctl is-failed -q opencode && return 1
    # shellcheck disable=SC2016
    [[ "$(as sh -c 'printf "user = \"opencode:%s\"\n" "$(jq -r .password ~/.config/opencode/service.json)" |
      curl -s -m 5 --noproxy "*" -K - http://127.0.0.1:4096/api/info | jq -r .version' 2>/dev/null || true)" == "$1" ]] && return 0
    sleep 2
  done
  return 1
}
healthy "$current" || die "OpenCode $current does not work now, so an update could not be judged. See: journalctl -u opencode"
stopped=1
systemctl stop opencode
# The sessions: a new version may change them in ways that the old one can't read.
as tar -C /home/opencode/.local/share -cf - opencode >"$state/data.tar.new"
mv "$state/data.tar.new" "$state/data.tar"
point "$want"
systemctl start opencode || true
stopped=0
if healthy "$want"; then
  for old in "$root"/2.*; do
    case "$(basename "$old")" in "$want" | "$current") ;; *) rm -rf "$old" ;; esac
  done
  notify "OpenCode updated from $current to $want."
else
  echo "$want" >>"$state/skip"
  stopped=1
  systemctl stop opencode || true
  point "$current"
  # shellcheck disable=SC2016
  as sh -c 'cd ~/.local/share && rm -rf opencode.old && mv opencode opencode.old && tar -xf - && rm -rf opencode.old' <"$state/data.tar"
  systemctl reset-failed opencode || true
  systemctl start opencode
  stopped=0
  healthy "$current" || die "OpenCode $want did not work, and neither does $current now. See: journalctl -u opencode"
  die "OpenCode $want did not work. $current is back, and $want will not be tried again."
fi
