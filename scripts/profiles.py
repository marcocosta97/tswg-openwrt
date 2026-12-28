# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Validate all data interpolated into package metadata and shell code."""
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
KEYS = 'board firmware channel build kernel abi arch'.split()
WORD = r'[a-zA-Z0-9][a-zA-Z0-9._-]*'
SHA = r'[a-f0-9]{64}'
URL = r'https://[a-zA-Z0-9.-]+/[a-zA-Z0-9._/-]+'


def require(condition, field):
    if not condition:
        raise ValueError(f'Invalid or incompatible profile field: {field}')


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), 'duplicate key')
    return obj


def fields(obj, keys):
    require(isinstance(obj, dict) and obj.keys() == set(keys.split()), keys)


def matches(pattern, value):
    require(isinstance(value, str) and re.fullmatch(pattern, value), value)


def read(path):
    return json.loads(path.read_text(), object_pairs_hook=unique)


def load_target(name, root=ROOT):
    matches(WORD + r'/[0-9]+', name)
    model, build = name.split('/')
    t = read(root / 'targets' / (name + '.json'))
    fields(t, 'board firmware channel build kernel abi arch platform asset revision service start '
              'marker gl_files crypto depends flash_kib update_kib ram_kib module_sha256 config_url '
              'config_sha256 extracted_sha256')
    for key in ('firmware', 'channel', 'arch', 'platform', 'asset'):
        matches(WORD, t[key])
    require(t['board'] == 'glinet,' + model and t['build'] == build, name)
    matches(r'\d+\.\d+\.\d+', t['kernel'])
    matches(re.escape(t['kernel']) + r'-[0-9]+-[0-9a-f]{32}', t['abi'])
    matches(URL, t['config_url'])
    matches(r'\.' + WORD, t['marker'])
    for key in ('revision', 'flash_kib', 'update_kib', 'ram_kib', 'start'):
        require(type(t[key]) is int and t[key] > 0, key)
    require(t['service'] == 'gl-multicall' and 10 <= t['start'] < 80, 'GL service')
    fields(t['gl_files'], '/usr/bin/gl_tailscale /usr/lib/oui-httpd/rpc/tailscale /etc/init.d/tailscale')
    for path, digest in t['gl_files'].items():
        if path == '/usr/bin/gl_tailscale':
            require(isinstance(digest, list) and digest, path)
            for value in digest:
                matches(SHA, value)
        else:
            matches(SHA, digest)
    for key in ('crypto', 'depends'):
        require(isinstance(t[key], list) and t[key], key)
    for dep in t['depends']:
        matches('kmod-' + WORD, dep)
    for mod in t['crypto']:
        fields(mod, 'module sha256 unload')
        matches(r'[a-z0-9][a-z0-9_-]*', mod['module'])
        matches(SHA, mod['sha256'])
        require(type(mod['unload']) is bool, 'unload')
    names = [m['module'].replace('-', '_') for m in t['crypto']]
    require(len(set(names + ['tswg'])) == len(names) + 1, 'crypto')
    platform = root / 'kernel' / t['platform']
    recipe = read(platform / 'platform.json')
    fields(recipe, 'arch kernel patches')
    require(all(recipe[k] == t[k] for k in ('arch', 'kernel')), 'platform')
    patches = recipe['patches']
    matches(r'\d+\.\d+', patches)
    versions = root / 'kernel/patches' / patches / 'versions'
    require(versions.read_text().splitlines().count(t['kernel']) == 1, 'patches')
    arch = read(root / 'architectures' / (t['arch'] + '.json'))
    fields(arch, 'kernel_arch cross_compile goarch go_options userspace_abi base_sha256 '
                 'daemon_sha256 agent_sha256 notices notices_sha256')
    for key in ('kernel_arch', 'cross_compile', 'goarch', 'userspace_abi', 'notices'):
        matches(WORD, arch[key])
    require(isinstance(arch['go_options'], dict), 'go_options')
    for key, value in arch['go_options'].items():
        require(key in ('GOMIPS', 'GOMIPS64', 'GOARM', 'GOARM64', 'GOAMD64', 'GO386'), key)
        matches(WORD, value)
    for key, value in (t | arch).items():
        if key.endswith('_sha256'):
            matches(SHA, value)
    return dict(t, **arch, patches=patches, name=name, model=model.upper(),
                version=build + '-' + str(t['revision']))


def validate(targets):
    for key in ('name', 'asset', 'detection'):
        values = [tuple(t[k] for k in KEYS) if key == 'detection' else t[key] for t in targets]
        require(values and len(set(values)) == len(values), 'missing or ambiguous ' + key)
