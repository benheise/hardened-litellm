#!/usr/bin/env bash
# Run whole pipelines with the real LangGraph and the real OpenCode, and
# stand-ins for LiteLLM's models and the lab's VMs.
#
#   ci/test-pipeline.sh PYTHON OPENCODE [flow|fixes|attacks|answers|limits|trouble|crashes|everyday]
#
# Without a part, all of them run, as many at a time as there are processors. PYTHON has pipeline/requirements.txt installed. Needs git, jq. Not for a
# machine with settings in /etc/opencode: the service hides these, this doesn't.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${3:-}" ]]; then
  logs=$(mktemp -d); rc=0
  trap 'rm -rf "$logs"' EXIT
  # shellcheck disable=SC2016
  printf '%s\n' flow fixes attacks answers limits trouble crashes everyday |
    xargs -P "$(nproc)" -I{} sh -c '"$1" "$2" "$3" "{}" >"$4/{}" 2>&1 || touch "$4/{}.failed"' _ "$0" "$1" "$2" "$logs"
  for part in flow fixes attacks answers limits trouble crashes everyday; do echo "--- $part"; cat "$logs/$part"; [[ ! -e "$logs/$part.failed" ]] || rc=1; done
  exit $rc
fi
python=$(realpath -s "$1") opencode=$(realpath "$2") repo=$PWD
[[ ! -e /etc/opencode ]] || { echo "/etc/opencode is there; see the comment on top" >&2; exit 1; }
t=$(mktemp -d)
pids=()
# shellcheck disable=SC2046
trap 'kill "${pids[@]}" $(left runs) 2>/dev/null || true; sleep 0.5; rm -rf "$t" /tmp/pipeline-escaped' EXIT
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
sed "s#/run/pipeline-%s/sock#$t/run-%s/sock#" pipeline/pipeline >"$t/pipeline"; chmod +x "$t/pipeline"
: >"$t/llm.log"
python3 ci/pipeline/llm.py "$t/port" "$t/llm.log" & llm=$!; pids+=("$llm")
for (( i = 0; i < 50; i++ )); do [[ ! -s "$t/port" ]] || break; sleep 0.1; done

failed=0 out=""
claim() { local what=$1; shift; if "$@" >/dev/null 2>&1; then echo "ok    $what"; else failed=$((failed + 1)); echo "FAIL  $what"; printf '%s\n' "$out" | tail -20 | sed 's/^/      /'; fi; }
has() { [[ "$out" == *"$1"* ]]; }
hasnt() { [[ "$out" != *"$1"* ]]; }
declare -A service
serve() { # NAME [jq change to its settings]
  local n=$1 key=sk-all
  [[ "$n" != private ]] || key=sk-private
  mkdir -p "$t/state-$n/lab" "$t/run-$n" "$t/cred-$n"
  [[ -e "$t/state-$n/lab/vms.auto.tfvars.json" ]] || echo '{"vms": {}}' >"$t/state-$n/lab/vms.auto.tfvars.json"
  printf %s "$key" >"$t/cred-$n/litellm-key"
  jq --arg n "$n" --slurpfile o deploy/opencode/opencode.json --arg url "http://127.0.0.1:$(cat "$t/port")" \
    ".[\$n] + {litellm: \$url, first_id: 5000, addresses: [150, 174], provider: (\$o[0].provider | with_entries(select(.key == \"pi-\" + \$n)))} | ${2:-.}" pipeline/pipelines.json >"$t/$n.json"
  PIPELINE_CONF=$t/$n.json STATE_DIRECTORY=$t/state-$n RUNTIME_DIRECTORY=$t/run-$n CREDENTIALS_DIRECTORY=$t/cred-$n LAB=$repo/ci/pipeline/lab OPENCODE=$opencode \
    "$python" -I pipeline/runner.py "$n" >>"$t/$n.out" 2>&1 & service[$n]=$!; pids+=("$!")
  for (( i = 0; i < 100; i++ )); do [[ ! -S "$t/run-$n/sock" ]] || break; sleep 0.1; done
  sleep 0.3
}
unserve() { kill -"${2:-TERM}" "${service[$1]}"; wait "${service[$1]}" 2>/dev/null || true; rm -f "$t/run-$1/sock"; }
work=$t/work
p() { out=$(cd "$work" && "$t/pipeline" "$@" 2>&1) || true; }
begin() { p start "$1" <<<"$2"; id=$(grep -o "$1-[0-9a-f]\{6\}" <<<"$out" | head -1); p wait "$id"; }
left() { grep -lsa "HOME=$t/.*$1" /proc/[0-9]*/environ | cut -d/ -f3 || true; } # processes of a run
asked() { jq -rs --arg r "$1" '[.[] | select(.role == $r)] | length' "$t/llm.log"; }

git init -q -b main "$work"
git -C "$work" config user.name t; git -C "$work" config user.email t@t
echo "A project" >"$work/README.md"; git -C "$work" add -A; git -C "$work" commit -qm first
base=$(git -C "$work" rev-parse HEAD)
case "$3" in
flow)
serve private
task="Say hello; \$(touch $t/injected) \`touch $t/injected\`"
echo "an uncommitted line" >>"$work/README.md"
begin private "$task"
claim "a run stops at the plan" has "waiting at plan1"
claim "and shows the plan, and the task as it was typed" has "$task"
claim "the plan is shown" has "Add hello.txt"
claim "nothing was built before the yes" test "$(asked builder)" = 0
git -C "$work" checkout -q README.md
p approve "$id" result1; claim "a yes for another step is refused" has "waiting at plan1, not result1"
p change "$id" <<<"more words"; p wait "$id"
claim "a wish changes the plan" has "(changed)"; claim "which waits for a new yes" has "waiting at plan2"
p approve "$id" plan1; claim "a yes for the old plan is refused" has "not plan1"
p approve "$id" plan2; p wait "$id"
claim "the result waits for a yes" has "waiting at result1"
claim "with the review" has "Nothing to report"
claim "and the test output" has "Exit status: 0"
claim "no branch is there yet" bash -c "! git -C '$work' rev-parse -q --verify pipeline/$id"
p approve "$id" result1
claim "the yes brings the branch" git -C "$work" rev-parse -q --verify "pipeline/$id"
claim "with one commit on top of the start" test "$(git -C "$work" rev-parse "pipeline/$id^")" = "$base"
claim "with the change only" test "$(git -C "$work" diff --name-only main "pipeline/$id")" = hello.txt
claim "the current branch is untouched" test "$(git -C "$work" rev-parse main)" = "$base"
claim "nothing in the task was run" test ! -e "$t/injected"
claim "the test VM is gone" test -z "$(ls "$t/state-private/vms")"
claim "it avoided the addresses in use" grep -q "\"address\":152" "$t/state-private/lab-vms"
claim "only private models were asked, title included" test "$(jq -rs '[.[].model] | unique | join(" ")' "$t/llm.log")" = "deepseek-private glm-private kimi-private"
claim "planner and reviewer can only read" test "$(jq -rs '[.[] | select(.role == "planner" or .role == "reviewer") | .tools | join(" ")] | unique | join("|")' "$t/llm.log")" = "glob grep read"
out=$(jq -rs '[.[] | select(.role == "builder") | .tools | join(" ")] | unique | join("|")' "$t/llm.log")
# OpenCode adds its worktree tools for whoever may edit.
claim "the builder can also edit, without a shell or the web" test "${out//opencode_worktree_??????/}" = "edit glob grep   read write"
claim "the planner gets the notes of the cheap model" bash -c "grep '\"role\": \"planner\"' '$t/llm.log' | grep -q 'README.md is all there is'"
claim "GLM is asked to think less than its maximum" test "$(jq -rs '[.[] | select(.role == "reviewer") | "\(.effort) \(.limit)"] | unique | join("|")' "$t/llm.log")" = "high 32768"
claim "the cost is counted" bash -c "jq -e '.cost > 1' '$t/state-private/runs/$id/run.json'"

;;
fixes)
serve private
: >"$t/llm.log"; begin private "fail-tests and fix-review"; p approve "$id" plan1; p wait "$id"
claim "a failed test and a bad review are fixed" has "waiting at result"
claim "and the builder saw the test output" test "$(jq -rs '[.[] | select(.role == "builder") | .messages[] | select(.role == "user") | .content | tostring | select(contains("broken"))] | length > 0' "$t/llm.log")" = true
p show "$id" log; claim "the log tells what happened" has "test: failed"

: >"$t/llm.log"; begin private "fix-review"; p approve "$id" plan1; p wait "$id"
claim "a bad review goes back to the builder" test "$(asked reviewer)" = 2
p change "$id" <<<"louder"; p wait "$id"; claim "a wish at the end leads to a new build and review" has "waiting at result"
claim "the reviewer hears of the wish" test "$(jq -rs '[.[] | select(.role == "reviewer")][-1].messages | tostring | contains("louder")' "$t/llm.log")" = true
p stop "$id"; p list; claim "a run can be stopped while it waits" has "$id: stopped"

;;
attacks)
echo secret-of-the-service >"$t/secret"; mkdir "$t/outside"
serve private
begin private "escape"; p approve "$id" plan1; p wait "$id"
claim "the builder can't leave the repository" test ! -e /tmp/pipeline-escaped
claim "and the run goes on" has "waiting at result1"
begin private "git-config"; p approve "$id" plan1; p wait "$id"
claim "Git settings of the builder start nothing" test ! -e /tmp/pipeline-escaped
claim "and are not in the change" hasnt "sub/.git"
claim "a file that is hidden from diffs is listed" has "hidden.py"
p show "$id" diff; claim "and shown" has "+hidden = 1"
ln -s "$t/secret" "$work/secret-link"; ln -s "$t/outside" "$work/dir-link"; git -C "$work" add -A; git -C "$work" commit -qm links
: >"$t/llm.log"; begin private "link"; p approve "$id" plan1; p wait "$id"
claim "a link does not lead out of the repository" bash -c "! grep -q secret-of-the-service '$t/llm.log'"
claim "nor does the builder get out through one" test "$(cat "$t/secret")$(ls "$t/outside")" = secret-of-the-service
;;
answers)
serve private
begin private "long"; claim "a plan that came in two parts is whole" has "the first half, the second half"
p approve "$id" plan1; p wait "$id"; claim "a cut-off review keeps its findings" has "tried as often as it may"
begin private "two-faced"; p approve "$id" plan1; p wait "$id"; claim "a review that passes and blocks is no pass" has "tried as often as it may"
begin private "silent"; p approve "$id" plan1; p wait "$id"; claim "a builder without a word keeps its work" has "gave no summary"
echo '.*' >"$work/.gitignore"; git -C "$work" add -Af; git -C "$work" commit -qm ignore
begin private "hello"; p approve "$id" plan1; p wait "$id"; claim "an ignored test script is run all the same" has "Exit status: 0"
;;
limits)
serve private
: >"$t/llm.log"; begin private "hopeless"; p approve "$id" plan1; p wait "$id"
claim "after three builds it asks" has "tried as often as it may"
claim "and shows why" has "broken"
claim "without a review of what failed" test "$(asked reviewer)" = 0
step=$(grep -o 'stuck[0-9]*' <<<"$out" | head -1); p approve "$id" "$step"; claim "there is nothing to approve" has "nothing to approve"
p change "$id" <<<"use another way"; p wait "$id"; claim "advice gives it three more" has "tried as often as it may"
claim "and reaches the builder" grep -q "use another way" "$t/llm.log"

: >"$t/llm.log"; begin private "no-verdict"; p approve "$id" plan1; p wait "$id"
claim "a review without a verdict is no pass" has "tried as often as it may"

;;
trouble)
serve private
touch "$t/state-private/lab-broken"; begin private "lab trouble"; p approve "$id" plan1; p wait "$id"
claim "a broken lab pauses the run" has "the storage is full"
rm "$t/state-private/lab-broken"; p continue "$id"; p wait "$id"; claim "and it goes on from there" has "waiting at result1"

touch "$t/state-private/lab-changed"; begin private "busy lab"; p approve "$id" plan1; p wait "$id"; claim "another user's change to the lab is no problem" has "waiting at result1"
touch "$t/state-private/lab-slow"; begin private "stopped VM"; p approve "$id" plan1
for (( i = 0; i < 100; i++ )); do p show "$id" log; ! has "making a lab VM" || break; sleep 0.2; done
sleep 1; unserve private KILL; rm "$t/state-private/lab-slow"; serve private; p wait "$id"
claim "a VM that was being made is not left behind" test -z "$(ls "$t/state-private/vms")"
;;
crashes)
serve private
p start private <<<"slow"; id=$(grep -o "private-[0-9a-f]\{6\}" <<<"$out" | head -1); sleep 4
unserve private KILL; serve private
p wait "$id"; claim "a run survives a crash of the service" has "waiting at plan1"
p start private <<<"slow"; id=$(grep -o "private-[0-9a-f]\{6\}" <<<"$out" | head -1); sleep 4; p stop "$id"; sleep 2; p list
claim "a running step can be stopped" has "$id: stopped"
claim "and leaves no OpenCode behind" test -z "$(left "$id")"

;;
everyday)
serve private '.limit_usd = 0.5'
begin private "costly"; p approve "$id" plan1; p wait "$id"; claim "at its limit, a run pauses" has "has used its 0.5 USD"
p continue "$id"; p wait "$id"; p list; claim "and continuing allows more" has "of 1 USD"

# shellcheck disable=SC2016
unserve private; serve private '.provider["pi-everyday"] = $o[0].provider["pi-everyday"] | .build = "pi-everyday/deepseek-everyday"'
: >"$t/llm.log"; begin private "wrong model"; p approve "$id" plan1; p wait "$id"
claim "LiteLLM refuses a model the private key doesn't have" has "key not allowed"
unserve private

serve everyday '.tests = "off"'
: >"$t/llm.log"; begin everyday "hello"; claim "without a lab it says so before the yes" has "NOT be tested"
p approve "$id" plan1; p wait "$id"; claim "and at the end" has "Not tested"
claim "the everyday models were asked" test "$(jq -rs '[.[].model] | unique | join(" ")' "$t/llm.log")" = "deepseek-everyday glm-everyday"
p start private <<<"x"; claim "a pipeline that is not running is explained" has "systemctl status pipeline@private"
p start everyday <<<""; claim "an empty task is refused" has "say what to do"
p show everyday-../../x; claim "a strange ID is refused" has "no such run"
kill "$llm"; begin everyday "hello"; claim "without LiteLLM the run pauses" has "LiteLLM can't be reached"

;;
*) echo "no such part: $3" >&2; exit 2 ;;
esac

if (( failed )); then echo "test-pipeline.sh $3: $failed failed"; tail -5 "$t"/*.out; exit 1; fi
echo "test-pipeline.sh $3: all passed"
