#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Package the committed project with the exact patched WireGuard sources."""
import argparse
from hashlib import sha256
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from build import archive
from profiles import ROOT, load_target
from release import pins, revision


def source(target, linux, output, commit):
    with TemporaryDirectory() as tmp:
        tree = Path(tmp) / 'tswg-openwrt'
        tree.mkdir()
        snapshot = subprocess.check_output(['git', 'archive', commit], cwd=ROOT)
        subprocess.run(['tar', '-xf', '-', '-C', tree], input=snapshot, check=True)
        if load_target(target['name'], tree) != target:
            raise ValueError('Profile differs from source snapshot')
        inputs = pins(tree / 'kernel' / target['platform'] / 'inputs')
        digest, url = inputs['linux.tar.gz']
        if sha256(linux.read_bytes()).hexdigest() != digest:
            raise ValueError('Unverified Linux archive')
        prefix = 'linux-' + url.rsplit('/', 1)[1]
        subprocess.run(['tar', '-xzf', linux.resolve(), '-C', tmp, prefix + '/Makefile',
                        prefix + '/drivers/net/wireguard'], check=True)
        subprocess.run(['sh', tree / 'kernel/stage-module.sh', target['kernel'],
                        target['patches'], Path(tmp) / prefix, tree / 'tswg'], check=True)
        for name in ('LICENSES/GPL-2.0', 'kernel/build.sh', 'package/install.sh', 'tswg/Makefile',
                     'tswg/include/uapi/linux/tswg.h'):
            if not (tree / name).is_file():
                raise ValueError(f'Missing source file: {name}')
        entries = []
        for file in sorted(tree.rglob('*')):
            if file.is_symlink() or file.name == "PROMPT.md":
                raise ValueError(f'Unexpected entry in source tree: {file}')
            if file.is_file():
                mode = 0o755 if file.stat().st_mode & 0o111 else 0o644
                entries.append((file.relative_to(tmp).as_posix(), mode, file.read_bytes()))
        with output.open('xb') as stream:
            archive(stream, entries)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target')
    parser.add_argument('linux', type=Path, help='pinned linux.tar.gz')
    parser.add_argument('output', type=Path, help='new source .tar.gz')
    args = parser.parse_args()
    source(load_target(args.target), args.linux, args.output, revision())
