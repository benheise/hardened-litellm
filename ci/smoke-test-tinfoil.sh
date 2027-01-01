#!/usr/bin/env bash
# Test the finished Tinfoil proxy image: what is in it, and that it connects to
# a real Tinfoil enclave and verifies it, with no way out but the egress proxy
# and its allowlist. Needs the internet, but no Tinfoil account.
#
#   ci/smoke-test-tinfoil.sh IMAGE EGRESS-IMAGE
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?usage: smoke-test-tinfoil.sh IMAGE EGRESS-IMAGE} egress=${2:?usage: smoke-test-tinfoil.sh IMAGE EGRESS-IMAGE}
c=tinfoil-smoke-$$
trap 'rc=$?; (( rc == 0 )) || { docker logs $c; docker logs $c-egress; } 2>&1 || true; docker rm -f $c $c-egress >/dev/null 2>&1 || true; docker network rm $c >/dev/null 2>&1 || true' EXIT
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; exit 1; }
hardened=(--read-only --user 65532:65532 --cap-drop ALL --security-opt no-new-privileges --pids-limit 64)

docker create --name "$c" "$image" >/dev/null
files=$(docker export "$c" | tar -t | grep -v '/$' | grep -vxE '\.dockerenv|dev/console|etc/(hostname|hosts|resolv.conf|mtab)' | sort | paste -sd' ')
docker rm "$c" >/dev/null
[[ "$files" == "LICENSE etc/ssl/certs/ca-certificates.crt healthcheck tinfoil-proxy" ]] || fail "the image holds something else: $files"
ok "nothing in the image but the two programs, the certificates and the licence"

docker network create --internal "$c" >/dev/null
docker run -d --name "$c-egress" "${hardened[@]}" --memory 64m --network bridge -v "$PWD/deploy/egress-allow.txt:/etc/egress/allow.txt:ro" "$egress" >/dev/null
docker network connect --alias egress "$c" "$c-egress"
docker run -d --name "$c" "${hardened[@]}" --memory 256m --network "$c" --network-alias tinfoil -e HTTPS_PROXY=http://egress:3128 "$image" --bind 0.0.0.0 --allowed-host tinfoil >/dev/null
for (( i = 0; i < 45; i++ )); do if docker exec "$c" /healthcheck 2>/dev/null; then break; fi; sleep 2; done
docker exec "$c" /healthcheck || fail "no verified connection to Tinfoil"
ok "connects to a Tinfoil enclave through egress, and verifies it"
! grep denied < <(docker logs "$c-egress" 2>&1) || fail "it needs a host that is not in deploy/egress-allow.txt"
ok "needs no host but those in deploy/egress-allow.txt"

# The way LiteLLM asks, by the service's name.
ask() { docker run --rm --network "$c" --entrypoint /bin/busybox docker.io/library/busybox:1.37 wget -q -O - -T 20 "$@" 2>&1 || true; }
grep -q '"deepseek-v4-1-flash"' <<<"$(ask http://tinfoil:3301/v1/models)" || fail "Tinfoil does not list deepseek-v4-1-flash"
grep -q '"kimi-k3-1-pro"' <<<"$(ask http://tinfoil:3301/v1/models)" || fail "Tinfoil does not list kimi-k3-1-pro"
ok "the models in config.yaml are there"
grep -q 401 <<<"$(ask --header 'Authorization: Bearer tk_not_a_key' --header 'Content-Type: application/json' --post-data '{"model":"deepseek-v4-1-flash","messages":[{"role":"user","content":"hi"}]}' http://tinfoil:3301/v1/chat/completions)" || fail "a wrong key was not refused by Tinfoil"
ok "a request reaches Tinfoil, which refuses a wrong key"
docker stats --no-stream --format '      memory: {{.MemUsage}}' "$c"
start=$SECONDS
docker stop -t 10 "$c" >/dev/null
(( SECONDS - start < 9 )) || fail "does not stop when told to"
echo "smoke-test-tinfoil.sh: all passed"
