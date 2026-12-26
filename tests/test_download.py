# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Exercise the public bootstrap without running a router installer."""
from hashlib import sha256
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


class DownloadTest(unittest.TestCase):
    def test_bootstrap(self):
        script = (Path(__file__).resolve().parents[1] / 'install.sh').read_text()
        payload = b'echo "$1" > result\n'
        script, count = re.subn(r'digest=[0-9a-f]{64}', 'digest=' + sha256(payload).hexdigest(), script)
        self.assertEqual(count, 1)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'archive').write_bytes(payload)
            curl = root / 'curl'
            curl.write_text('''#!/bin/sh
while test "$1" != -o; do shift; done
echo "$2" > download
cp archive "$2"
exit "$rc"
''')
            curl.chmod(0o700)
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ['PATH'])

            (root / 'install.sh').write_text(script)

            def run(*args, rc='0'):
                if '-' in args:
                    return subprocess.run(['sh', 'install.sh', *args], input=payload,
                                          cwd=tmp, env=env, capture_output=True)
                return subprocess.run(['sh', '-s', '--', *args], input=script, text=True,
                                      cwd=tmp, env=dict(env, rc=rc), capture_output=True)

            result = root / 'result'
            self.assertNotEqual(run(rc='18').returncode, 0)
            self.assertFalse(result.exists())
            self.assertFalse(Path((root / 'download').read_text().strip()).exists())
            self.assertEqual(run('verify', '-').returncode, 0)
            self.assertFalse(result.exists())
            self.assertEqual(run().returncode, 0)
            self.assertEqual(result.read_text(), 'install\n')
            self.assertEqual(run('check', '-').returncode, 0)
            self.assertEqual(result.read_text(), 'check\n')
            (root / 'archive').write_bytes(payload + b'# changed\n')
            self.assertNotEqual(run().returncode, 0)
            self.assertEqual(result.read_text(), 'check\n')


if __name__ == '__main__':
    unittest.main()
