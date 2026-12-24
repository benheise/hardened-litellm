"""Entrypoint of the hardened image. It has no shell, so this takes the place
of upstream's docker-entrypoint.sh for the one mode this stack uses, the full
proxy.

Reads every file in /run/secrets/litellm into the variable of the same name,
builds DATABASE_URL from DB_PASSWORD, and becomes the LiteLLM process.
"""
import os
import re
import sys

SECRETS = "/run/secrets/litellm"


def main():
    env = os.environ
    names = sorted(os.listdir(SECRETS)) if os.path.isdir(SECRETS) else []
    for name in names:
        path = os.path.join(SECRETS, name)
        if not os.path.isfile(path):
            continue
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", name):
            print(f"start.py: ignoring secret file {name!r} (names are A-Z, 0-9 and _)", file=sys.stderr)
            continue
        try:
            with open(path, encoding="utf-8") as f:
                value = f.read().strip()
        except PermissionError:
            sys.exit(f"start.py: cannot read the secret {name}; it must belong to UID {os.getuid()}")
        if value:
            env[name] = value
    if "DATABASE_URL" not in env and "DB_PASSWORD" in env:
        env["DATABASE_URL"] = f"postgresql://litellm:{env['DB_PASSWORD']}@db:5432/litellm"
    env.pop("DB_PASSWORD", None)
    for name in ("LITELLM_MASTER_KEY", "LITELLM_SALT_KEY", "DATABASE_URL"):
        if not env.get(name):
            sys.exit(f"start.py: {name} is not set")
    os.execv("/app/.venv/bin/python", ["python", "/app/.venv/bin/litellm", *sys.argv[1:]])


main()
