# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Use synthetic artifacts to verify the self-extracting installer."""
from contextlib import redirect_stdout
from hashlib import sha256
from io import BytesIO, StringIO
from pathlib import Path
import re
import runpy
import subprocess
import tarfile
import tempfile
import unittest


class BuildTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.build = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'scripts/build.py'))['build']
        self.inputs = [b'kernel', bytes(range(256)) * 10, b'agent']
        g = self.build.__globals__
        module, daemon, agent = [sha256(v).hexdigest() for v in self.inputs]
        g['AGENT'] = agent
        g['target']['module_sha256'] = module
        g['DAEMON'] = daemon

    def test_pins(self):
        for index in range(3):
            args = self.inputs.copy()
            args[index] += b'!'
            with self.assertRaises(ValueError):
                self.build(*args, self.root/'failed')
            self.assertFalse((self.root/'failed').exists())

    def test_kernel_metadata(self):
        g = self.build.__globals__
        script = g['render']('check.sh') + '\ncheck_kernel "$1"\n'
        target = g['target']
        control = self.root / 'kernel.control'
        for field in (None, 'Package', 'Version', 'Architecture'):
            fields = {'Package': 'kernel', 'Version': target['abi'], 'Architecture': target['arch']}
            if field:
                fields[field] += '-other'
            control.write_text(''.join(f'{k}: {v}\n' for k, v in fields.items()))
            result = subprocess.run(['sh', '-s', '--', str(control)], input=script, text=True)
            self.assertEqual(result.returncode == 0, field is None, field)

    def test_layout(self):
        with redirect_stdout(StringIO()):
            for name in ('a', 'b'):
                self.build(*self.inputs, self.root/name)
        bundle = (self.root/'a.run').read_bytes()
        self.assertEqual(bundle, (self.root/'b.run').read_bytes())
        start = int(re.search(rb'\noffset=(\d+)', bundle)[1]) - 1
        header = bundle[:start].decode()
        self.assertIn('mkdir -p "$stage/usr/libexec/tswg"', header)
        self.assertTrue(header.endswith('exit 0\n'))
        self.assertNotRegex(header, r'@[A-Z_]+@')
        subprocess.run(['sh', '-n'], input=bundle[:start], check=True)
        files = {}
        for package in sorted((self.root/'a').glob('*.ipk')):
            data = package.read_bytes()
            self.assertIn(sha256(data).hexdigest()+'  '+package.name, header)
            self.assertEqual(data, bundle[start:start+len(data)])
            start += len(data)
            with tarfile.open(package) as pkg:
                with tarfile.open(fileobj=BytesIO(pkg.extractfile('./control.tar.gz').read())) as control:
                    preinst = control.extractfile('./preinst').read()
                    for dest, allowed in [('/', False), ('', False), (str(self.root), True)]:
                        check = subprocess.run(['sh'], input=preinst, env={'IPKG_INSTROOT': dest}, capture_output=True)
                        self.assertEqual(check.returncode == 0, allowed)
                with tarfile.open(fileobj=BytesIO(pkg.extractfile('./data.tar.gz').read())) as tar:
                    for entry in tar:
                        self.assertTrue(entry.name.startswith('./usr/libexec/tswg/'))
                        name = Path(entry.name).name
                        self.assertEqual(entry.mode, 0o644 if name in ('tswg.ko', 'NOTICE') else 0o755)
                        files[name] = tar.extractfile(entry).read()
                        self.assertIn(sha256(files[name]).hexdigest()+'  '+name, header)
        self.assertEqual(start, len(bundle))
        self.assertEqual(set(files), {'tswg', 'init', 'agent', 'tswgd', 'tswg.ko', 'NOTICE'})
        for credit in (b'2026 Marco Costa', b'Tailscale Inc', b'Jason A. Donenfeld',
                       b'GNU GENERAL PUBLIC LICENSE', b'github.com/tailscale/wireguard-go@'):
            self.assertIn(credit, files['NOTICE'])
        self.assertIn(b'"$base/NOTICE"', files['tswg'])
        for name in ('tswg', 'init'):
            subprocess.run(['sh', '-n'], input=files[name], check=True)
        self.assertEqual([files[n] for n in ('tswg.ko','tswgd','agent')], self.inputs)


if __name__ == '__main__':
    unittest.main()
