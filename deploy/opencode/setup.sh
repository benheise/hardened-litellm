#!/usr/bin/env bash
# Point OpenCode (Desktop or terminal, version 1 or 2) on this Mac or Linux
# computer at the LiteLLM stack on the Pi. Windows: setup.ps1.
#
#   bash deploy/opencode/setup.sh [URL] [--keep-providers]
#
#   URL               where this computer reaches LiteLLM, such as
#                     http://192.168.1.2:4000; install.sh on the Pi shows it.
#                     Default http://127.0.0.1:4000, the near end of an SSH
#                     tunnel (README, "OpenCode").
#   --keep-providers  leave OpenCode's other providers on. By default only the
#                     Pi's are, so that code can't go to another one by mistake.
#
# Asks for a key that "install.sh --opencode" made on the Pi, checks it, and
# writes two files in ~/.config/opencode: litellm-key, and the Pi's models in
# opencode.json. An opencode.json that is there is saved first, and its other
# settings are kept. Run it again after a change on the Pi.
#
# The key decides what OpenCode can use. With LITELLM_KEY that is every model.
# With LITELLM_KEY_PRIVATE it is the private ones only, and LiteLLM refuses the
# rest, whatever OpenCode does. Run this again with the other key to switch.
#
# Needs: curl, jq (part of macOS 15 and later).
set -euo pipefail
umask 077

url=http://127.0.0.1:4000 keep=0
for a in "$@"; do
  case "$a" in
    --keep-providers) keep=1 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    http://* | https://*) url=${a%/}; url=${url%/v1} ;;
    *) echo "unknown argument: $a (see --help)" >&2; exit 2 ;;
  esac
done
die() { printf 'STOPPED: %s\n' "$*" >&2; exit 1; }
for tool in curl jq; do command -v "$tool" >/dev/null || die "$tool is needed. Install it (macOS: brew install $tool; Debian or Ubuntu: sudo apt install $tool) and run this again."; done
template=$(cd "$(dirname "$0")" && pwd)/opencode.json
[ -f "$template" ] || die "$template is missing. Run this script from the complete folder."
case "$url" in
  https://* | http://127.0.0.1 | http://127.0.0.1:* | http://localhost | http://localhost:*) ;;
  *) echo "Note: $url is plain HTTP, so your code and the key cross the network unencrypted." ;;
esac

dir=${XDG_CONFIG_HOME:-$HOME/.config}/opencode
keyfile=$dir/litellm-key
file=$dir/opencode.json
if [ -e "$dir/opencode.jsonc" ]; then
  [ ! -e "$file" ] || die "there is both an opencode.json and an opencode.jsonc in $dir. OpenCode 2 reads only one of them; join them and run this again."
  file=$dir/opencode.jsonc
fi

have=""
[ ! -s "$keyfile" ] || have=" (Enter keeps the one you have)"
key=""
if [ -t 0 ]; then
  printf 'Key for OpenCode, from the Pi, not shown%s: ' "$have"
  read -rs key || key=""
  echo
else IFS= read -r key || true; fi
key=$(printf %s "$key" | tr -d '[:space:]')
[ -n "$key" ] || key=$(cat "$keyfile" 2>/dev/null || true)
[ -n "$key" ] || die "no key given; nothing was changed. On the Pi: sudo cat /opt/stacks/litellm/secrets/opencode/LITELLM_KEY"

# The key goes in through a pipe, so that it is on no command line.
answer=$(printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -sS -m 20 -K - -w '\n%{http_code}' "$url/v1/models") ||
  die "cannot reach LiteLLM at $url. Nothing was changed. On your network, give the Pi's address: setup.sh http://192.168.1.2:4000. With an SSH tunnel, open it first: ssh -N -L 4000:127.0.0.1:4000 you@your-pi"
code=${answer##*$'\n'} body=${answer%$'\n'*}
case "$code" in
  200) ;;
  401 | 403) die "LiteLLM does not accept this key. Nothing was changed." ;;
  *) die "$url answered with status $code, not as LiteLLM does. Nothing was changed." ;;
esac
ids=$(jq -c '[.data[].id]' <<<"$body" 2>/dev/null) || die "$url did not answer as LiteLLM does. Nothing was changed."

# The template, without the models that this key may not use.
new=$(jq --arg url "$url" --argjson ids "$ids" '
  .provider |= with_entries(
    .value.options.baseURL |= sub("^BASE_URL"; $url)
    | .value.models |= with_entries(select(.key as $k | $ids | index($k)))
    | select(.value.models | length > 0))
  | .enabled_providers = [.enabled_providers[] as $p | select(.provider | has($p)) | $p]
  | if .provider["pi-everyday"] then . else .model = (.provider | to_entries | first | if . then "\(.key)/\(.value.models | keys | first)" else null end) end' "$template")
[ "$(jq '.provider | length' <<<"$new")" -gt 0 ] || die "this key gives no model that this script knows. On the Pi, run: sudo bash deploy/pi-updater/install.sh --opencode"

old='{}'
if [ -s "$file" ]; then
  old=$(jq -e 'select(type == "object")' "$file" 2>/dev/null) ||
    die "$file has comments or an error, so this script can't change it safely. Nothing was changed. Remove the comments, or move the file away, and run this again."
  ! jq -e 'has("providers")' <<<"$old" >/dev/null ||
    die "$file uses OpenCode 2's own format (\"providers\"), which can't be mixed with the one written here. Move the file away and run this again, or add the Pi by hand from $template."
fi
merged=$(jq -n --argjson old "$old" --argjson new "$new" --argjson keep "$keep" '
  def pi: startswith("pi-everyday") or startswith("pi-private") or startswith("pi-anthropic") or startswith("pi-openai");
  $old + {"$schema": $new["$schema"], share: $new.share}
  | .provider = (($old.provider // {} | with_entries(select(.key | pi | not))) + $new.provider)
  # A small model of another provider would get the start of each chat, for its title.
  | del(.small_model)
  | ([$old.enabled_providers[]? | select(pi | not)]) as $others
  | if $keep == 1 then
      (if ($old.model // "pi-everyday" | pi) then .model = $new.model else . end)
      | if $others == [] then del(.enabled_providers) else .enabled_providers = $others + $new.enabled_providers end
    else .enabled_providers = $new.enabled_providers | .model = $new.model end
  | if .disabled_providers then .disabled_providers -= $new.enabled_providers else . end')

mkdir -p "$dir"
if [ -s "$file" ]; then
  saved=$file.before-$(date +%Y%m%d-%H%M%S)
  cp -p "$file" "$saved"
  echo "Your settings so far are saved in $saved"
fi
printf %s "$key" >"$keyfile.new" && mv "$keyfile.new" "$keyfile"
printf '%s\n' "$merged" >"$file" # not by mv: the file can be a link

echo "OpenCode now has these models from $url:"
jq -r '.provider[] | .name as $p | .models[] | "  \($p)  \(.name)"' <<<"$new"
[ "$keep" = 1 ] || echo "Its other providers are off (enabled_providers in $file)."
if jq -e '[.agent, .command, .mode, .plugin, .mcp, .experimental | select(. != null and . != {} and . != [])] | length > 0' <<<"$old" >/dev/null; then
  echo "Note: your settings have agents, commands, plugins or MCP servers of their own. These can name another model or send code elsewhere; look them through."
fi
echo "Quit OpenCode completely and open it again."
