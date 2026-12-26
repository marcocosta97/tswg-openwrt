#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Build the Mango 2 alpha installer from verified local artifacts."""
import argparse
import gzip
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import re
import tarfile


ROOT = Path(__file__).resolve().parents[1]
HERE = ROOT / 'package'
DAEMON = '5e4e195a4bb38e2d3e9bcb8c0325aa5cd6efd485514ab841fb1ba71da26f285f'
AGENT = '050951165ce61975b4c3c533cf8ccd9eba2ac903565ed0495bdbaeff74234df4'


def load_target():
    name = 'gl-mg1300/1087'
    path = ROOT / "targets" / (name + ".json")
    target = json.loads(path.read_text())
    model, build = name.split("/")
    # The profile supplies unquoted shell words in the generated preflight.
    if (target.keys() != {"board", "firmware", "channel", "build", "arch", "kernel", "abi", "module_sha256"}
            or not all(isinstance(v, str) and re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.,_-]*", v)
                       for v in target.values())
            or target["board"] != "glinet," + model or target["build"] != build
            or not re.fullmatch(r"[a-f0-9]{64}", target["module_sha256"])
            or target["arch"] != "mipsel_24kc" or not target["abi"].startswith(target["kernel"] + "-")):
        raise ValueError(f"Inconsistent target profile: {name}")
    return dict(target, model=model.upper())


target = load_target()


def kernel_deps(abi):
    return (f"kernel (= {abi}), kmod-udptunnel4, kmod-udptunnel6, "
            "kmod-crypto-lib-chacha20poly1305, kmod-crypto-lib-curve25519")


def archive(destination, entries):
    with gzip.GzipFile(filename="", fileobj=destination, mode="wb", mtime=0, compresslevel=6) as stream, \
            tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, mode, body in entries:
            entry = tarfile.TarInfo("./" + name)
            entry.mode = mode
            entry.size = len(body)
            tar.addfile(entry, BytesIO(body))


def package(output, name, names, depends, payload):
    arch = target['arch']
    version = '1087-1'
    files = [('usr/libexec/tswg/' + n, 0o644 if n in ('tswg.ko', 'NOTICE') else 0o755, payload[n])
             for n in names]
    control = (
        f"Package: {name}\nVersion: {version}\nArchitecture: {arch}\n"
        "Maintainer: Marco Costa\n"
        f"Installed-Size: {sum(len(body) for _, _, body in files)}\n"
        "Description: Tailscale kernel support for GL-MG1300 build 1087\n"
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


def notices():
    names = ['LICENSE', 'NOTICE.md', 'LICENSES/BSD-3-Clause', 'LICENSES/GPL-2.0',
             'LICENSES/Linux-COPYING', 'LICENSES/Linux-syscall-note', 'LICENSES/Tailscale-kernel-LICENSE',
             'LICENSES/Tailscale-BSD-3-Clause', 'LICENSES/Go-dependencies.txt']
    return b'\n'.join(name.encode() + b'\n\n' + (ROOT / name).read_bytes() for name in names)


def render(name, **fields):
    text = (HERE / name).read_text().replace('@CHECK@', (HERE / 'check.sh').read_text())
    for key, value in (target | fields).items():
        text = text.replace('@' + key.upper() + '@', str(value))
    return text


def manifest(files):
    return '\n'.join(f'{sha256(data).hexdigest()}  {name}' for name, data in files.items())


def build(module, daemon, agent, out):
    if (sha256(module).hexdigest() != target['module_sha256'] or
            sha256(daemon).hexdigest() != DAEMON or
            sha256(agent).hexdigest() != AGENT):
        raise ValueError('Unverified module, daemon or supervisor')
    files = {'tswg.ko': module, 'tswgd': daemon, 'agent': agent,
             'init': (HERE / 'init.sh').read_bytes(), 'NOTICE': notices()}
    files['tswg'] = render('tswg.sh', files=manifest(files)).encode()
    bundle = out.with_name(out.name + '.run')
    if bundle.exists():
        raise FileExistsError(bundle)
    out.mkdir()
    kmod = package(out, 'kmod-tswg', ['tswg.ko'], kernel_deps(target['abi']), files)
    user = package(out, 'tailscale-tswg', ['tswgd', 'agent', 'init', 'tswg', 'NOTICE'],
                   'kmod-tswg (= 1087-1)', files)
    archives = {p.name: p.read_bytes() for p in (kmod, user)}
    script = render('install.sh', kmod=kmod.name, user=user.name, kmod_size=kmod.stat().st_size,
                    archives=manifest(archives), payload=manifest(files))
    offset = str(len(script.encode()) + 1).ljust(len('@OFFSET@'))
    header = script.replace('@OFFSET@', offset).encode()
    assert len(header) + 1 == int(offset) and header.endswith(b'exit 0\n')
    with bundle.open('xb') as stream:
        stream.write(header)
        for data in archives.values():
            stream.write(data)
    print(manifest({bundle.name: bundle.read_bytes()}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ['module', 'daemon', 'agent', 'output']:
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    build(args.module.read_bytes(), args.daemon.read_bytes(), args.agent.read_bytes(), args.output)
