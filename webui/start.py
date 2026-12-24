"""Entrypoint of the hardened Open WebUI image, in place of upstream's start.sh.

Reads every file in /run/secrets/webui into the variable of the same name and
becomes the Open WebUI server.
"""
import os
import re
import sys

SECRETS = "/run/secrets/webui"


def main():
    env = os.environ
    for name in sorted(os.listdir(SECRETS)) if os.path.isdir(SECRETS) else []:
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
    # Without a key Open WebUI would sign sessions with a known default.
    if not env.get("WEBUI_SECRET_KEY"):
        sys.exit("start.py: WEBUI_SECRET_KEY is not set")
    os.execv(sys.executable, [
        "python3", "-m", "uvicorn", "open_webui.main:app",
        "--host", "0.0.0.0", "--port", "8080", "--workers", "1",
        # Upstream trusts X-Forwarded-For from everyone. Here only a proxy that
        # FORWARDED_ALLOW_IPS names may say who the client is.
        "--forwarded-allow-ips", env.get("FORWARDED_ALLOW_IPS") or "127.0.0.1",
        *sys.argv[1:],
    ])


main()
