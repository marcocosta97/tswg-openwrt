# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Only temporary test directories contain additional profiles."""
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from build import bootstrap
from profiles import ROOT, load_target
import release


class DownloadTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for directory in ('architectures', 'kernel', 'targets'):
            shutil.copytree(ROOT / directory, self.root / directory)
        profile = self.root / 'targets/gl-mg1300/1087.json'
        self.packages = []
        for model, build in [('gl-mg1300', '1087'), ('gl-mg1300', '1088'), ('test-router', '1087')]:
            path = self.root / 'targets' / model / (build + '.json')
            if path != profile:
                path.parent.mkdir(exist_ok=True)
                data = dict(json.loads(profile.read_text()), board='glinet,' + model, build=build,
                            asset=model + '-' + build)
                path.write_text(json.dumps(data))
            t = load_target(model + '/' + build, self.root)
            file = self.root / (t['asset'] + '.run')
            file.write_text(f'echo "{model}/{build} $*" > result\n')
            self.packages.append((t, file))
        self.script = bootstrap(self.packages)
        self.device(self.packages[0][0])
        self.log = self.root / 'download'
        self.result = self.root / 'result'
        curl = self.root / 'curl'
        curl.write_text("""#!/bin/sh
echo "$*" >> download
while test "$1" != -o; do shift; done
cp "${3##*/}" "$2"
exit "$rc"
""")
        curl.chmod(0o700)

    def device(self, t):
        for path, key in [('tmp/sysinfo/board_name', 'board'), ('etc/glversion', 'firmware'),
                          ('etc/version.type', 'channel'), ('etc/version.build', 'build')]:
            f = self.root / path
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(t[key])
        self.control = self.root / 'usr/lib/opkg/info/kernel.control'
        self.control.parent.mkdir(parents=True, exist_ok=True)
        self.control.write_text(f"Package: kernel\nVersion: {t['abi']}\nArchitecture: {t['arch']}\n")

    def invoke(self, *args, data=None, rc=0):
        script = self.script.replace('uname -r', 'echo 5.10.176')
        for d in ['/tmp/sysinfo', '/etc/', '/usr/lib/opkg', '/usr/libexec/']:
            script = script.replace(d, str(self.root) + d)
        env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ['PATH'], rc=str(rc))
        if data is None:
            cmd = ['sh', '-s', '--', *args]
            data = script.encode()
        else:
            cmd = ['sh', '-c', script, 'sh', *args]
        return subprocess.run(cmd, cwd=self.root, input=data, env=env, capture_output=True)

    def test_default_and_release_order(self):
        t = self.packages[0][0]
        base = self.root/'usr/libexec/tswg'
        self.assertEqual(self.invoke().returncode, 0)
        self.assertEqual(self.result.read_text().strip(), t['name'] + ' install')
        self.log.unlink()
        base.mkdir(parents=True)
        (base/'.installed').touch()
        for old, new, expected in [
            ('0.1.0-alpha.4', '0.1.0-alpha.6', 'update'),
            ('0.1.0-alpha.6', '0.1.0-alpha.6', 'current'),
            ('0.1.0-alpha.10', '0.1.0-alpha.9', 'reject'),
            ('0.1.0-alpha.10', '0.1.0-beta.1', 'update'),
            ('0.1.0-beta.9', '0.1.0-rc.1', 'update'),
            ('0.1.0-rc.1', '0.1.0', 'update'),
            ('0.1.0', '0.1.0-rc.2', 'reject'),
            ('0.1.0', '0.1.1-alpha.1', 'update'),
            ('0.1.0-alpha.3', '0.1.0', 'reject'),
            ('0.0.9', '0.1.0', 'reject'),
            ('0.1.0-rc.01', '0.1.0', 'reject'),
            ('0.1.0-unknown', '0.1.0', 'reject'),
        ]:
            with self.subTest(old=old, new=new):
                (base/'tswg').write_text(f"echo profile={t['name']}\necho package=v{old}\n")
                with patch('build.TAG', 'v'+new):
                    self.script = bootstrap(self.packages)
                res = self.invoke()
                self.assertEqual(res.returncode == 0, expected != 'reject', res.stderr)
                self.assertEqual(self.log.exists(), expected == 'update')
                if self.log.exists():
                    self.assertEqual(self.result.read_text().strip(), t['name'] + ' update')
                    self.log.unlink()

    def test_select(self):
        for t, _ in self.packages:
            self.device(t)
            res = self.invoke('check')
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(self.result.read_text().strip(), t['name'] + ' check')
            self.assertIn('--proto-redir =https', self.log.read_text())
            self.assertIn('/' + t['asset'] + '.run', self.log.read_text())
            self.log.unlink()

    def test_reject_before_download(self):
        t = self.packages[0][0]
        for key in ['board', 'build', 'channel', 'firmware', 'abi', 'arch']:
            self.device(dict(t, **{key: 'other'}))
            self.assertIn(b'Detected', self.invoke().stderr)
        self.device(t)
        self.control.write_text(self.control.read_text() + 'Architecture: other\n')
        self.assertNotEqual(self.invoke().returncode, 0)
        self.control.unlink()
        self.assertNotEqual(self.invoke().returncode, 0)
        self.device(t)
        row = next(line for line in self.script.splitlines() if line.startswith(t['name'] + ' '))
        self.script = self.script.replace(row, row + '\n' + row)
        self.assertIn(b'Ambiguous', self.invoke().stderr)
        self.assertFalse(self.log.exists())
        self.assertFalse(self.result.exists())

    def test_local_and_off_router(self):
        t, file = self.packages[0]
        other = self.packages[1][1]
        self.assertNotEqual(self.invoke('install', other.name).returncode, 0)
        self.assertNotEqual(self.invoke('verify', '--target', t['name'], other.name).returncode, 0)
        self.assertNotEqual(self.invoke('verify', '-', data=b'corrupt').returncode, 0)
        self.assertFalse(self.result.exists())
        self.assertEqual(self.invoke('install', '--yes', '-', data=file.read_bytes()).returncode, 0)
        self.assertEqual(self.result.read_text().strip(), t['name'] + ' install --yes')
        self.result.unlink()
        self.control.unlink()
        self.assertEqual(self.invoke('verify', '-', data=file.read_bytes()).returncode, 0)
        self.assertEqual(self.invoke('verify', other.name).returncode, 0)
        self.assertFalse(self.result.exists())
        self.assertFalse(self.log.exists())

    def test_bad_download(self):
        self.assertNotEqual(self.invoke(rc=18).returncode, 0)
        self.packages[0][1].write_text('echo corrupt > result')
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertFalse(self.result.exists())

    def test_profiles(self):
        t, file = self.packages[0]
        with self.assertRaises(ValueError):
            bootstrap(self.packages + [(t, file)])
        for name in ['../1087', 'x/../../bad', 'gl-mg1300/999999']:
            with self.assertRaises((ValueError, FileNotFoundError)):
                load_target(name, self.root)
        profile = self.root / 'targets/gl-mg1300/1087.json'
        obj = json.loads(profile.read_text())
        for field, bad in [('kernel', '5.10.177'), ('arch', 'other'), ('marker', '$(bad)'),
                           ('asset', 'bad path'), ('config_url', 'http://unsafe')]:
            profile.write_text(json.dumps(dict(obj, **{field: bad})))
            with self.assertRaises(ValueError):
                load_target(t['name'], self.root)
        profile.write_text('{"arch":1,"arch":2}')
        with self.assertRaises(ValueError):
            load_target(t['name'], self.root)

    def test_profile_keys(self):
        target = self.packages[0][0]
        keys = release.profile_keys([target])
        self.assertEqual(keys, release.profile_keys([dict(target, asset='new', revision=2, update_kib=42000, flash_kib=57000, ram_kib=36000)]))
        for field, component in [('module_sha256', 'kernel'), ('config_sha256', 'kernel'),
                                 ('agent_sha256', 'userspace'), ('go_options', 'userspace')]:
            changed = release.profile_keys([dict(target, **{field: 'changed'})])
            self.assertEqual([k for k in keys if keys[k] != changed[k]], [component])
        more = release.profile_keys([target, self.packages[1][0]])
        self.assertTrue(all(more[k] != keys[k] for k in keys))

    def test_cached_userspace_runs_same_tests(self):
        calls = []
        for step in ('test', 'userspace'):
            args = ['build.sh', '--all', '--step', step, '--out', str(self.root)]
            with patch.object(sys, 'argv', args), patch.object(release, 'fetch'), \
                    patch.object(release, 'run') as run, patch.object(release, 'userspace') as compiler, \
                    patch.object(release, 'verified'), patch.object(release.shutil, 'copy2'):
                release.main()
                self.assertEqual(compiler.called, step == 'userspace')
                calls.append([c.args for c in run.call_args_list if c.args[:2] == ('go', 'test')])
        self.assertEqual(calls[0], calls[1])
        self.assertEqual(len(calls[0]), 2)
        self.assertIn('./wgengine/router/osrouter', calls[0][1])
        self.assertIn('TestRouteDevServiceTUN', ' '.join(calls[0][1]))

    def test_shared_userspace(self):
        targets = [t for t, _ in self.packages]
        def compile_once(t, ts, path, env):
            path.mkdir()
            for f in ('agent', 'tswgd'):
                (path / f).write_bytes(b'test')
        for t in targets:
            t['agent_sha256'] = t['daemon_sha256'] = sha256(b'test').hexdigest()
        with patch.object(release, 'run'), patch.object(release, 'fetch'), \
                patch.object(release, 'userspace', side_effect=compile_once) as compiler:
            release.compile_userspace(targets, self.root, self.root)
            self.assertEqual(compiler.call_count, 1)
        self.assertNotEqual(release.variant(targets[0]), release.variant(dict(targets[0], userspace_abi='other')))
