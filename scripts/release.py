#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Build complete packages from one clean revision. Inputs are cached by digest."""
import argparse
import json
from hashlib import sha256
import os
from pathlib import Path
import re
import shutil
import subprocess
from tempfile import TemporaryDirectory

from profiles import ROOT, SHA, URL, WORD, load_target, matches, require, validate


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def pins(file):
    result = {}
    for line in file.read_text().splitlines():
        digest, name, url = line.split()
        matches(SHA, digest)
        matches(WORD, name)
        matches(URL, url)
        require(name not in result, name)
        result[name] = digest, url
    return result


def verified(path, digest):
    require(sha256(path.read_bytes()).hexdigest() == digest, path)
    return path


def fetch(cache, files, dest):
    dest.mkdir(parents=True, exist_ok=True)
    for name, (digest, url) in files.items():
        path = cache / digest / name
        if not path.exists():
            path.parent.mkdir(parents=True, exist_ok=True)
            with TemporaryDirectory(dir=path.parent) as tmp:
                tmpfile = Path(tmp) / name
                run('curl', '-fsSL', '--retry', '3', '--proto', '=https', '--proto-redir',
                    '=https', '-o', tmpfile, url)
                verified(tmpfile, digest).replace(path)
        link = dest / name
        if not link.exists():
            link.symlink_to(path)
        verified(link, digest)


def userspace(t, ts, output, env):
    tools = pins(ROOT / 'scripts/inputs')
    rev = tools['ts.tar.gz'][1].split('/')[-1]
    go_rev = (ts / 'go.toolchain.rev').read_text().strip()
    require('/build-' + go_rev + '/' in tools['go.tar.gz'][1], 'Go toolchain')
    run(ROOT / 'scripts/build-daemon.sh', output, cwd=ts, env=dict(
        env, GOARCH=t['goarch'], BASE_SHA256=t['base_sha256'], TS_REVISION=rev, **t['go_options']))
    bins = [verified(output / file, t[key + '_sha256'])
            for file, key in [('tswgd', 'daemon'), ('agent', 'agent')]]
    metadata = subprocess.check_output(['go', 'version', '-m', *bins], env=env, text=True)
    notice = verified(ROOT / 'LICENSES' / t['notices'], t['notices_sha256']).read_text()
    linked = {name + '@' + version for name, version in re.findall(
        r'^\s*dep\s+(\S+)\s+(\S+)', metadata, re.M) if name != 'tailscale.com'}
    listed = set(re.findall(r'^([^ \n]+@v[^ \n]+)', notice, re.M))
    require(linked and linked == listed and 'tailscale.com @ ' + rev in notice and
            'Tailscale Go @ ' + go_rev in notice and '\t=>\t' not in metadata, 'Go notices')


def kernel(t, inputs, output):
    run('sh', ROOT / 'kernel/build.sh', inputs, output, env=dict(
        os.environ, ARCH=t['kernel_arch'], CROSS_COMPILE=t['cross_compile'],
        KERNEL=t['kernel'], PATCHES=t['patches'], PLATFORM=t['platform'],
        CONFIG_SHA256=t['extracted_sha256'], MODULE_SHA256=t['module_sha256']))


def variant(t):
    # All targets in one run use the same source snapshot, toolchain and flags.
    return (t['goarch'], t['userspace_abi'], tuple(sorted(t['go_options'].items())), t['service'])


def profile_keys(targets):
    # Package names, revisions and installer limits do not affect compiled files.
    fields = {
        'userspace': 'name arch service goarch go_options userspace_abi base_sha256 daemon_sha256 '
                     'agent_sha256 notices notices_sha256',
        'kernel': 'name arch platform kernel kernel_arch cross_compile patches config_url '
                  'config_sha256 extracted_sha256 module_sha256',
    }
    keys = {}
    for step, names in fields.items():
        inputs = [{k: t[k] for k in names.split()} for t in targets]
        keys[step] = sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()
    return keys


def compile_userspace(targets, out, cache):
    with TemporaryDirectory(dir=out) as tmp:
        work = Path(tmp)
        fetch(cache, pins(ROOT / 'scripts/inputs'), work)
        ts = work / 'ts'
        ts.mkdir()
        run('tar', '-xzf', work / 'ts.tar.gz', '-C', ts, '--strip-components=1')
        run('patch', '-p1', '-F0', '-f', '-i', ROOT / 'scripts/tswg.patch', cwd=ts)
        run('tar', '-xzf', work / 'go.tar.gz', '-C', work)
        env = dict(os.environ, GOROOT=str(work / 'go'), PATH=str(work / 'go/bin') + ':' + os.environ['PATH'],
                   GOTOOLCHAIN='local', GOFLAGS='-mod=readonly', CGO_ENABLED='0')
        sup = ROOT / 'supervisor'
        run('go', 'test', '-count=1', sup / 'alpha-policy.go', sup / 'alpha-supervisor_linux.go',
            sup / 'alpha-policy_test.go', cwd=ts, env=env)
        run('go', 'test', '-count=1', '-run', '^(TestTSWG|TestUDPSockets|TestRouteDevServiceTUN$)',
            './wgengine', './wgengine/magicsock', './wgengine/router/osrouter', cwd=ts, env=env)
        built = {}
        for t in targets:
            key = variant(t)
            if key not in built:
                built[key] = work / str(len(built))
                userspace(t, ts, built[key], env)
            dest = out / t['name']
            dest.mkdir(parents=True, exist_ok=True)
            for file, field in [('tswgd', 'daemon_sha256'), ('agent', 'agent_sha256')]:
                shutil.copy2(verified(built[key] / file, t[field]), dest / file)


def revision():
    dirty = subprocess.check_output(['git', 'status', '--porcelain', '--untracked-files=all'], cwd=ROOT)
    require(not dirty, 'release requires a clean checkout')
    return subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()


def distribute(targets, out, cache, commit):
    from build import bootstrap, build, manifest
    from source import source

    with TemporaryDirectory(dir=out) as tmp:
        dist = Path(tmp) / 'dist'
        dist.mkdir()
        packages = []
        for t in targets:
            path = out / t['name']
            bundle = build(t, *(path.joinpath(n).read_bytes() for n in ('tswg.ko', 'tswgd', 'agent')),
                           Path(tmp) / t['asset'])
            packages.append((t, bundle.rename(dist / bundle.name)))
            digest, _ = pins(ROOT / 'kernel' / t['platform'] / 'inputs')['linux.tar.gz']
            source(t, cache / digest / 'linux.tar.gz', dist / (t['asset'] + '-source.tar.gz'), commit)
        script = dist / 'install.sh'
        script.write_text(bootstrap(packages))
        for t, path in packages:
            run('sh', script, 'verify', '--target', t['name'], path)
        checks = manifest({f.name: f.read_bytes() for f in sorted(dist.iterdir())})
        (dist / 'SHA256SUMS').write_text(checks + '\n')
        require(revision() == commit, 'checkout changed during build')
        dist.rename(out / 'dist')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('targets', nargs='*', metavar='MODEL/BUILD')
    parser.add_argument('--all', action='store_true', help='all tracked target profiles')
    parser.add_argument('--step', choices=['test', 'userspace', 'kernel', 'package', 'cache-keys'])
    parser.add_argument('--out', type=Path, default=ROOT / 'out')
    args = parser.parse_args()
    require(args.all != bool(args.targets), 'specify targets or --all')
    commit = revision() if args.step in (None, 'package') else None
    names = args.targets
    if args.all:
        names = [p.relative_to(ROOT / 'targets').with_suffix('').as_posix()
                 for p in sorted((ROOT / 'targets').glob('*/*.json'))]
    targets = [load_target(n) for n in names]
    validate(targets)
    if args.step == 'cache-keys':
        for name, key in profile_keys(targets).items():
            print(f'{name}={key}')
        return
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    if commit and (out / 'dist').exists():
        parser.error('dist already exists. Choose a fresh --out directory')
    cache = ROOT / 'out/inputs'
    if args.step in (None, 'test', 'userspace'):
        # Test the same patched sources on a cache hit without producing new binaries.
        compile_userspace([] if args.step == 'test' else targets, out, cache)
    if args.step in (None, 'kernel'):
        for t in targets:
            files = pins(ROOT / 'kernel' / t['platform'] / 'inputs')
            files['ikconfig.ipk'] = t['config_sha256'], t['config_url']
            path = out / t['name']
            path.mkdir(parents=True, exist_ok=True)
            with TemporaryDirectory(dir=path) as tmp:
                inputs = Path(tmp) / 'inputs'
                fetch(cache, files, inputs)
                kernel(t, inputs, Path(tmp) / 'build')
                (Path(tmp) / 'build/tswg.ko').replace(path / 'tswg.ko')
    if commit:
        distribute(targets, out, cache, commit)


if __name__ == '__main__':
    main()
