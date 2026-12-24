"""Build stage: collect what the final image adds to its distroless base.

  assemble.py OUT

Copies the Python that the packages were installed into, the application, and
the few Debian libraries that Python's modules need and the base lacks. Each
library's package record goes along, so that vulnerability scanners see it.
"""
import glob
import os
import re
import shutil
import subprocess
import sys

out = sys.argv[1]
multiarch = "/usr/lib/" + subprocess.run(["dpkg-architecture", "-qDEB_HOST_MULTIARCH"], capture_output=True, text=True).stdout.strip() \
    if shutil.which("dpkg-architecture") else glob.glob("/usr/lib/*-linux-gnu")[0]
# What gcr.io/distroless/cc-debian13 has.
BASE = {"libc6", "libgcc-s1", "libgomp1", "libssl3t64", "libstdc++6", "libzstd1", "zlib1g"}
lib = "/usr/local/lib/python3.12"

# Python itself: no installer, headers, test suite, GUI, terminal or dbm modules.
for path in ["test", "idlelib", "tkinter", "turtledemo", "ensurepip", "lib2to3", "pydoc_data", "site-packages/pip",
             *(os.path.relpath(p, lib) for pattern in ("config-*", "site-packages/pip-*", "site-packages/setuptools*", "lib-dynload/_tkinter*",
               "lib-dynload/_curses*", "lib-dynload/readline*", "lib-dynload/_dbm*", "lib-dynload/_gdbm*", "lib-dynload/_crypt*",
               "lib-dynload/_test*", "lib-dynload/_xxtest*", "lib-dynload/xx*") for p in glob.glob(f"{lib}/{pattern}"))]:
    path = os.path.join(lib, path)
    shutil.rmtree(path) if os.path.isdir(path) else os.path.exists(path) and os.unlink(path)

elf = [p for p in glob.glob("/usr/local/lib/**/*.so*", recursive=True) if os.path.isfile(p)] + ["/usr/local/bin/python3.12"]
needed = set()
for i in range(0, len(elf), 50):
    text = subprocess.run(["ldd", *elf[i:i + 50]], capture_output=True, text=True).stdout
    needed |= set(re.findall(r"=> ((?:/usr)?/lib/\S+)", text))

os.makedirs(out + multiarch)
status = out + "/var/lib/dpkg/status.d"
os.makedirs(status)
for path in sorted(needed):
    real = path if path.startswith("/usr/") else "/usr" + path
    for owner in (real, path):  # Debian records some libraries without /usr
        found = subprocess.run(["dpkg-query", "-S", owner], capture_output=True, text=True)
        if found.returncode == 0:
            break
    else:
        target = os.path.realpath(real)
        found = subprocess.run(["dpkg-query", "-S", target], capture_output=True, text=True, check=True)
    package = found.stdout.split(":")[0]
    if package in BASE:
        continue
    shutil.copy2(os.path.realpath(real), out + multiarch + "/" + os.path.basename(real))
    with open(f"{status}/{package}", "w") as f:
        f.write(subprocess.run(["dpkg-query", "-s", package], capture_output=True, text=True, check=True).stdout)
    print("library", os.path.basename(real), "from", package)

os.makedirs(out + "/usr/local/bin")
shutil.copy2("/usr/local/bin/python3.12", out + "/usr/local/bin/python3.12")
os.symlink("python3.12", out + "/usr/local/bin/python3")
os.symlink("python3.12", out + "/usr/local/bin/python")
shutil.copytree(lib, out + lib, symlinks=True)
# In the default library folder, because there is no ldconfig to run.
shutil.copy2("/usr/local/lib/libpython3.12.so.1.0", out + multiarch)
shutil.copytree("/app", out + "/app", symlinks=True)
os.makedirs("/data")
# Root owns everything, and only root may write to it.
for root, dirs, files in os.walk(out):
    for name in dirs + files:
        path = os.path.join(root, name)
        os.chown(path, 0, 0, follow_symlinks=False)
        if not os.path.islink(path):
            os.chmod(path, (os.stat(path).st_mode | 0o444 | (0o111 if os.path.isdir(path) else 0)) & 0o0755)
