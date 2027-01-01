#!/usr/bin/env bash
# Test the finished egress image: what is in it, and that it lets through what
# it should. The rules themselves are tested by egress/main_test.go during the
# build, and the proxy in front of LiteLLM by ci/smoke-test.sh.
#
#   ci/smoke-test-egress.sh IMAGE
#
#   HOSTS  what to connect to, if this machine can't reach the whole allowlist
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?usage: smoke-test-egress.sh IMAGE}
c=egress-smoke-$$
trap 'rc=$?; (( rc == 0 )) || docker logs $c 2>&1 || true; docker rm -f $c >/dev/null 2>&1 || true' EXIT
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }
hardened=(--read-only --user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --memory 64m --pids-limit 64)

docker create --name "$c" "$image" >/dev/null
files=$(docker export "$c" | tar -t | grep -v '/$' | grep -vxE '\.dockerenv|dev/console|etc/(hostname|hosts|resolv.conf|mtab)')
docker rm "$c" >/dev/null
[[ "$files" == egress ]] || fail "the image holds more than the program: $files"
ok "nothing in the image but the program"

! docker run --rm "${hardened[@]}" -v "$PWD/README.md:/etc/egress/allow.txt:ro" "$image" 2>/dev/null || fail "starts with a file that is no allowlist"
ok "refuses to start with a bad allowlist"

docker run -d --name "$c" "${hardened[@]}" -p 127.0.0.1::3128 -v "$PWD/deploy/egress-allow.txt:/etc/egress/allow.txt:ro" "$image" >/dev/null
for (( i = 0; i < 20; i++ )); do if docker exec "$c" /egress -check 2>/dev/null; then break; fi; sleep 0.5; done
docker exec "$c" /egress -check || fail "does not answer"
via=http://$(docker port "$c" 3128 | head -1)
# --noproxy '': this machine's own settings don't count. -k: only the way there is tested.
get() { curl -s -k -m 20 --noproxy '' -x "$via" -o /dev/null -w '%{http_connect} %{http_code}' "$@" || true; }
for host in ${HOSTS:-$(sed 's/#.*//; /^\*/d' deploy/egress-allow.txt)}; do
  got=$(get "https://$host/")
  [[ "$got" =~ ^200\ [1-5][0-9][0-9]$ ]] || fail "no answer from $host ($got)"
done
ok "${HOSTS:-every host in deploy/egress-allow.txt} answers through it"
[[ "$(get https://example.com/)" == "403 000" ]] || fail "example.com was not refused"
got=$(get --connect-to example.com:443:raw.githubusercontent.com:443 https://example.com/)
[[ "$got" == "200 000" ]] || fail "another name behind an allowed host was not refused ($got)"
grep -q 'asks for "example.com"' < <(docker logs "$c" 2>&1) || fail "the wrong name is not in the log"
ok "refuses other hosts, and other names behind an allowed host"
docker stats --no-stream --format '      memory: {{.MemUsage}}' "$c"
start=$SECONDS
docker stop -t 10 "$c" >/dev/null
(( SECONDS - start < 5 )) || fail "does not stop when told to"
echo "smoke-test-egress.sh: all passed"
