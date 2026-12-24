"""Last build step: remove the shell, apk and every package that isn't listed.

A Python script, because the shell's own command names are links to busybox.
apk doesn't own those links and would leave them behind.
"""
import os
import sys

for top in ("/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin"):
    real = os.path.realpath(top)
    if not os.path.isdir(real):
        continue
    for name in os.listdir(real):
        path = os.path.join(real, name)
        if os.path.islink(path) and os.path.basename(os.readlink(path)) == "busybox":
            os.unlink(path)
os.unlink(__file__)
with open("/etc/apk/world", "w") as f:
    f.write("\n".join(sys.argv[1:]) + "\n")
os.execv("/usr/bin/apk", ["apk", "add", "--no-network", "--no-scripts"])
