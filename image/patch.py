"""Build step: two changes that let Prisma, the database client, run without
the shell tools it starts. The build fails if upstream's text has changed.
"""
import pathlib
import py_compile

import prisma.binaries.platform as platform


def replace(path, old, new):
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise SystemExit(f"patch.py: {path} has changed; expected exactly one {old!r}")
    path.write_text(text.replace(old, new), encoding="utf-8")


# The client runs "cat" to read a file.
source = pathlib.Path(platform.__file__)
replace(
    source,
    """    process = subprocess.run(
        ['cat', '/etc/os-release'], stdout=subprocess.PIPE, check=True
    )
    output = str(process.stdout, sys.getdefaultencoding())
""",
    """    with open('/etc/os-release', encoding='utf-8') as f:
        output = f.read()
""",
)
py_compile.compile(str(source), doraise=True, invalidation_mode=py_compile.PycInvalidationMode.CHECKED_HASH)

# The migration command starts through "env", which is part of busybox.
cli = pathlib.Path("/opt/prisma/binaries/node_modules/.bin/prisma").resolve()
replace(cli, "#!/usr/bin/env node\n", "#!/usr/bin/node\n")
