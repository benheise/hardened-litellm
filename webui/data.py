"""Back up and restore Open WebUI's data folder (accounts, chats, uploads).

  data.py backup   > FILE   safe while Open WebUI runs
  data.py check    < FILE   fails unless FILE is a complete backup
  data.py restore  < FILE   replaces the data; Open WebUI must be stopped
"""
import os
import shutil
import sqlite3
import sys
import tarfile
import tempfile

DATA = os.environ.get("DATA_DIR", "/app/backend/data")
DB = "webui.db"
SNAPSHOT = ".backup.db"
# Downloads that come back by themselves, and SQLite's working files.
SKIP = {"cache", SNAPSHOT, SNAPSHOT + "-journal", DB, DB + "-wal", DB + "-shm"}
END = "backup-complete"


def integrity(path):
    with sqlite3.connect(path) as db:
        if db.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            sys.exit(f"data.py: {path} is damaged")
        db.execute("SELECT count(*) FROM user").fetchone()


def backup():
    snapshot = os.path.join(DATA, SNAPSHOT)
    if os.path.exists(snapshot):
        os.unlink(snapshot)
    try:
        # SQLite's own copy, so a change made at the same time can't tear it.
        source = sqlite3.connect(f"file:{DATA}/{DB}?mode=ro", uri=True)
        target = sqlite3.connect(snapshot)
        with target:
            source.backup(target)
        target.close()
        source.close()
        integrity(snapshot)
        with tarfile.open(fileobj=sys.stdout.buffer, mode="w|gz", compresslevel=3) as tar:
            tar.add(snapshot, DB)
            for name in sorted(os.listdir(DATA)):
                if name not in SKIP:
                    tar.add(os.path.join(DATA, name), name)
            # Last, so that a backup that was cut short is recognised.
            tar.addfile(tarfile.TarInfo(END))
    finally:
        if os.path.exists(snapshot):
            os.unlink(snapshot)


def check():
    names = []
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|gz") as tar:
        for member in tar:
            names.append(member.name)
    if DB not in names or names[-1] != END:
        sys.exit("data.py: this is not a complete backup")


def restore():
    # Unpack beside the live data first: a bad file must not cost what is there.
    new = tempfile.mkdtemp(prefix=".restore-", dir=DATA)
    try:
        with tarfile.open(fileobj=sys.stdin.buffer, mode="r|gz") as tar:
            tar.extractall(new, filter="data")
        if not os.path.exists(os.path.join(new, END)):
            sys.exit("data.py: this is not a complete backup; nothing was changed")
        os.unlink(os.path.join(new, END))
        integrity(os.path.join(new, DB))
        for name in os.listdir(DATA):
            path = os.path.join(DATA, name)
            if path == new:
                continue
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path)
            else:
                os.unlink(path)
        for name in os.listdir(new):
            os.rename(os.path.join(new, name), os.path.join(DATA, name))
    finally:
        shutil.rmtree(new, ignore_errors=True)


actions = {"backup": backup, "check": check, "restore": restore}
if len(sys.argv) != 2 or sys.argv[1] not in actions:
    sys.exit(__doc__)
actions[sys.argv[1]]()
