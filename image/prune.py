"""Build step: remove Python packages this gateway never loads.

usage: python prune.py NAME...

Each NAME is removed with the file list that its own metadata holds, so the
metadata goes too and scanners don't report what is no longer there.
"""
import importlib.metadata as md
import pathlib
import shutil
import sys

for name in sys.argv[1:]:
    dist = md.distribution(name)  # fails the build when upstream drops it: update the list then
    version = dist.version
    root = pathlib.Path(dist.locate_file("")).resolve()
    dirs = set()
    for f in dist.files or []:
        p = pathlib.Path(dist.locate_file(f)).resolve()
        if p.is_file():
            p.unlink()
        cached = p.parent / "__pycache__"
        if p.suffix == ".py" and cached.is_dir():
            for c in cached.glob(p.stem + ".*.pyc"):
                c.unlink()
        dirs.update(d for d in [cached, *p.parents] if root in d.parents)
    for d in sorted(dirs, key=lambda d: len(d.parts), reverse=True):
        if d.is_dir() and not any(d.iterdir()):
            d.rmdir()
    left = pathlib.Path(dist._path)
    if left.is_dir():
        shutil.rmtree(left)
    print("removed", name, version)
