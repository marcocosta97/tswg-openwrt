#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Build a target installer from verified local artifacts."""
import argparse
import gzip
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import re
import tarfile

from profiles import KEYS, ROOT, load_target, validate

HERE = ROOT / 'package'
TAG = 'v0.1.0-alpha.7'


def kernel_deps(t):
    return ', '.join([f"kernel (= {t['abi']})", *t['depends']])


def detection(t):
    return ' '.join(t[k] for k in KEYS)


def bootstrap(packages):
    validate([t for t, _ in packages])
    rows = []
    for t, path in packages:
        if path.name != t['asset'] + '.run':
            raise ValueError(f"Unexpected package name: {path}")
        rows.append(f"{t['name']} {path.name} {sha256(path.read_bytes()).hexdigest()} {detection(t)}")
    return render({}, 'bootstrap.sh', table='\n'.join(sorted(rows)),
                  base='https://github.com/marcocosta97/tswg-openwrt/releases/download/' + TAG)


def archive(destination, entries):
    with gzip.GzipFile(filename="", fileobj=destination, mode="wb", mtime=0, compresslevel=6) as stream, \
            tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, mode, body in entries:
            entry = tarfile.TarInfo("./" + name)
            entry.mode = mode
            entry.size = len(body)
            tar.addfile(entry, BytesIO(body))


def package(target, output, name, names, depends, payload):
    arch = target['arch']
    version = target['version']
    files = [('usr/libexec/tswg/' + n, 0o644 if n in ('tswg.ko', 'NOTICE') else 0o755, payload[n])
             for n in names]
    control = (
        f"Package: {name}\nVersion: {version}\nArchitecture: {arch}\n"
        "Maintainer: Marco Costa\n"
        f"Installed-Size: {sum(len(body) for _, _, body in files)}\n"
        f"Description: Tailscale kernel support for {target['model']} build {target['build']}\n"
        f"Depends: {depends}\n"
    )
    members = [("debian-binary", 0o644, b"2.0\n")]
    preinst = b'''#!/bin/sh
set -eu
cd -P "${IPKG_INSTROOT:?Use the tswg installer with an offline root}"
test "$(pwd -P)" != /
'''
    metadata = [('control', 0o644, control.encode()), ('preinst', 0o755, preinst)]
    for member, entries in (("control", metadata), ("data", files)):
        tar = BytesIO()
        archive(tar, entries)
        members.append((f"{member}.tar.gz", 0o644, tar.getvalue()))
    destination = output / f"{name}_{version}_{arch}.ipk"
    with destination.open("xb") as stream:
        archive(stream, members)
    print(f"{destination.name}\t{destination.stat().st_size} bytes")
    return destination


def notices(target):
    deps = 'LICENSES/' + target['notices']
    if sha256((ROOT / deps).read_bytes()).hexdigest() != target['notices_sha256']:
        raise ValueError('Unverified Go notices')
    names = ['LICENSE', 'NOTICE.md', 'LICENSES/BSD-3-Clause', 'LICENSES/GPL-2.0',
             'LICENSES/Linux-COPYING', 'LICENSES/Linux-syscall-note', 'LICENSES/Tailscale-kernel-LICENSE',
             'LICENSES/Tailscale-BSD-3-Clause', deps]
    return b'\n'.join(name.encode() + b'\n\n' + (ROOT / name).read_bytes() for name in names)


def render(target, name, **fields):
    text = (HERE / name).read_text()
    for key, part in [('CHECK', 'check.sh'), ('DETECT', 'detect.sh'),
                      ('VERSIONS', 'version.sh'), ('SUMMARY', 'summary.sh'),
                      ('PROVIDER', 'provider.sh'), ('ACTIVE', 'active.sh'),
                      ('RECOVERY', 'recovery.sh'), ('HEALTH', 'health.sh'), ('USAGE', 'usage.txt')]:
        if '@' + key + '@' in text:
            text = text.replace('@' + key + '@', (HERE / part).read_text().rstrip())
    if target:
        pins = dict(target['gl_files'])
        fields['gl_hashes'] = '|'.join(pins.pop('/usr/bin/gl_tailscale'))
        for mod in target['crypto']:
            pins[f"/lib/modules/{target['kernel']}/{mod['module']}.ko"] = mod['sha256']
        fields.update(key=detection(target), pins='\n'.join(f'{v}  {k}' for k, v in pins.items()),
                      crypto_modules=' '.join(m['module'] + ':' + m['module'].replace('-', '_')
                                              for m in target['crypto']),
                      release_modules=' '.join(m['module'].replace('-', '_') for m in
                                               reversed(target['crypto']) if m['unload']))
    params = {'tag': TAG} | target | fields | {'offset': '@OFFSET@'}
    return re.sub(r'@([A-Z_]+)@', lambda m: str(params[m[1].lower()]), text)


def manifest(files):
    return '\n'.join(f'{sha256(data).hexdigest()}  {name}' for name, data in files.items())


def build(target, module, daemon, agent, out):
    if (sha256(module).hexdigest() != target['module_sha256'] or
            sha256(daemon).hexdigest() != target['daemon_sha256'] or
            sha256(agent).hexdigest() != target['agent_sha256']):
        raise ValueError('Unverified module, daemon or supervisor')
    files = {'tswg.ko': module, 'tswgd': daemon, 'agent': agent,
             'init': render(target, 'init.sh').encode(), 'NOTICE': notices(target)}
    files['tswg'] = render(target, 'tswg.sh', files=manifest(files)).encode()
    bundle = out.with_name(out.name + '.run')
    if bundle.exists():
        raise FileExistsError(bundle)
    out.mkdir()
    kmod = package(target, out, 'kmod-tswg', ['tswg.ko'], kernel_deps(target), files)
    # opkg checks each IPK's uncompressed size against free flash before UBIFS compression.
    user = package(target, out, 'tailscale-tswg', ['tswgd'],
                   f"kmod-tswg (= {target['version']})", files)
    agent_pkg = package(target, out, 'tswg-agent', ['agent', 'init', 'tswg', 'NOTICE'],
                        f"tailscale-tswg (= {target['version']})", files)
    archives = {p.name: p.read_bytes() for p in (kmod, user, agent_pkg)}
    script = render(target, 'install.sh', kmod=kmod.name, user=user.name, kmod_size=kmod.stat().st_size,
                    agent_pkg=agent_pkg.name, user_size=user.stat().st_size,
                    archives=manifest(archives), payload=manifest(dict(sorted(files.items()))))
    offset = str(len(script.encode()) + 1).ljust(len('@OFFSET@'))
    header = script.replace('@OFFSET@', offset).encode()
    assert len(header) + 1 == int(offset) and header.endswith(b'exit 0\n')
    with bundle.open('xb') as stream:
        stream.write(header)
        for data in archives.values():
            stream.write(data)
    print(manifest({bundle.name: bundle.read_bytes()}))
    return bundle


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('target')
    for key in ['module', 'daemon', 'agent', 'output']:
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    build(load_target(args.target), args.module.read_bytes(), args.daemon.read_bytes(), args.agent.read_bytes(), args.output)
