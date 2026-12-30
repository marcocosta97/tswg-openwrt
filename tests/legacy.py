# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Exercise real, pinned previous packages without running their binaries or scripts."""
from io import BytesIO
from pathlib import Path
import re
import tarfile
from tempfile import TemporaryDirectory

from test_install import RouterTest
from release import ROOT, fetch, pins


def payload(data):
    # Alpha 4 used two IPKs, later packages split the daemon out into a third.
    start = int(re.search(rb'\noffset=(\d+)', data)[1]) - 1
    sizes = [int(n) for n in re.findall(rb'\| head -c (\d+) >"\$tmp/', data[:start])]
    files = {}
    for size in [*sizes, len(data) - start - sum(sizes)]:
        with tarfile.open(fileobj=BytesIO(data[start:start + size])) as pkg:
            archive = pkg.extractfile('./data.tar.gz').read()
        with tarfile.open(fileobj=BytesIO(archive)) as tree:
            for member in tree:
                if member.isfile():
                    files[Path(member.name).name] = tree.extractfile(member).read()
        start += size
    return files


def check(bundle):
    router = RouterTest()
    try:
        router.setUp()
        router.previous_install()
        files = payload(bundle.read_bytes())
        router.assertEqual(set(files), {'NOTICE', 'agent', 'init', 'tswg', 'tswg.ko', 'tswgd'})
        for name, content in files.items():
            (router.base / name).write_bytes(content)
        router.call(router.script, 'update', '--yes')
        router.call(router.base / 'agent', '--tswg-exchange')
        router.call(router.script, 'recover')
        router.assertFalse(router.previous.exists())
        router.call(router.script, 'update', '--yes')
        router.call(router.cli, 'rollback')
        for name, content in files.items():
            router.assertEqual((router.base / name).read_bytes(), content, name)
        router.assertEqual(router.saved.read_text(), 'private-saved')
        print(bundle.name, 'upgrade, recovery and rollback passed')
    finally:
        router.doCleanups()


if __name__ == '__main__':
    inputs = pins(ROOT / 'tests/legacy-inputs')
    with TemporaryDirectory() as tmp:
        fetch(ROOT / 'out/inputs', inputs, Path(tmp))
        for name in inputs:
            check(Path(tmp) / name)
