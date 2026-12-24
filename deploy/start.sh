#!/bin/sh
# Runs inside the LiteLLM container. Exports every file in /run/secrets/litellm
# as a variable of the same name, then starts the image's own entrypoint.
set -eu
dir=/run/secrets/litellm
for f in "$dir"/*; do
  [ -f "$f" ] || continue
  name=${f##*/}
  case "$name" in
    [!A-Z]* | *[!A-Z0-9_]*) echo "start.sh: ignoring secrets/litellm/$name (names are A-Z, 0-9 and _)" >&2; continue ;;
  esac
  [ -r "$f" ] || { echo "start.sh: cannot read secrets/litellm/$name; it must belong to UID 65532" >&2; exit 1; }
  value=$(cat "$f")
  [ -n "$value" ] || continue
  export "$name=$value"
done
: "${LITELLM_MASTER_KEY:?secrets/litellm/LITELLM_MASTER_KEY is missing}"
: "${LITELLM_SALT_KEY:?secrets/litellm/LITELLM_SALT_KEY is missing}"
: "${DB_PASSWORD:?secrets/litellm/DB_PASSWORD is missing}"
export DATABASE_URL="postgresql://litellm:$DB_PASSWORD@db:5432/litellm"
unset DB_PASSWORD value
exec /app/docker-entrypoint.sh "$@"
