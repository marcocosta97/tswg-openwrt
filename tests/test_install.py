# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
"""Run generated bundles in sh with an isolated filesystem and fake router tools."""
from contextlib import redirect_stdout
from hashlib import sha256
from io import StringIO
import os
from pathlib import Path
import pty
import re
import select
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import build

TOOLS = {
    'logger': 'echo "$*" >> "$R/boot-log"',
    'uname': 'echo 5.10.176',
    'df': 'echo "disk 100000 0 99999"',
    'uci': '''case "$1" in
    changes) test ! -f "$R/pending" || echo pending; exit 0 ;;
    set) test "$2" = tailscale.settings.enabled=0; echo 0 > "$R/enabled"; exit 0 ;;
    revert) test "$2" = tailscale.settings.enabled; echo 1 > "$R/enabled"; exit 0 ;;
esac
case "$3" in
    network.lan.ipaddr) cat "$R/address" 2>/dev/null || echo 192.168.9.1 ;;
    network.lan.netmask) echo 255.255.255.0 ;;
    tailscale.settings) echo settings ;;
    tailscale.settings.killswitch) cat "$R/native" ;;
    tailscale.settings.port) cat "$R/port" 2>/dev/null ;;
    tailscale.settings.state_file) cat "$R/state_file" 2>/dev/null ;;
    tailscale.settings.enabled) cat "$R/enabled" ;;
    ts-fix.settings.kill_switch) echo 1 ;;
    ts-fix.settings.ks_follow_exit_node) echo 0 ;;
    *) exit 1 ;;
esac''',
    'ipcalc.sh': 'echo NETWORK=192.168.9.0; echo PREFIX=24',
    'ip': '''case "$*" in
    "-4 route show table 52") test -f "$R/no-route" || echo "default dev tailscale0" ;;
    "-4 rule show pref 5280") test ! -f "$R/block" || echo '5280: from all iif br-lan blackhole' ;;
    "-4 rule show pref 5100") test ! -f "$R/rule-error" || exit 1
        if test -f "$R/rule"; then
            awk '$1=="pref" {print $2":", $5,$6,$7,$8,$3,$4,$9,$10,$11,$12; next} {print}' "$R/rule"
        fi ;;
    "-4 rule add "*) test ! -f "$R/rule"; shift 3; echo "$*" > "$R/rule" ;;
    "-4 rule del "*) shift 3; test "$(cat "$R/rule")" = "$*"; rm "$R/rule" ;;
    *) test -e "$R/sys/class/net/tailscale0" && echo tswg ;;
esac''',
    'sleep': ':', 'jsonfilter': 'cat; test ! -f "$R/no-exit"',
    'flock': ':', 'nft': '''case "$*" in
    "list tables") if test -f "$R/table"; then echo 'table inet tswg_alpha'; fi ;;
    "-s -n list table inet tswg_alpha") cat "$R/table" ;;
    "delete table inet tswg_alpha") test ! -e "$R/fail-delete" && rm "$R/table" ;;
    *) exit 1 ;;
esac''', 'pidof': 'exit 1',
    'timeout': 'shift; exec "$@"',
    'mount': '''mv "$4" "$R/covered"
ln "$3" "$4"
echo "1 2 3 4 $4" >"$R/proc/self/mountinfo"''',
    'umount': '''mv "$R/covered" "$1"
: > "$R/proc/self/mountinfo"''',
    'insmod': '''name=$(basename "$1" .ko | tr - _)
mkdir "$R/sys/module/$name"
echo live > "$R/sys/module/$name/initstate"''',
    'rmmod': '''if test -f "$R/busy"; then rm "$R/busy"; exit 1; fi
rm "$R/sys/module/$1/initstate"; rmdir "$R/sys/module/$1"''',
    'opkg': '''test "$1" = --offline-root
for pkg in "$6" "$7" "$8"; do
    tar -xOf "$pkg" ./data.tar.gz | tar -xz -C "$2"
done
if test -e "$R/interrupt"; then echo invalid >> "$2/usr/libexec/tswg/NOTICE"; fi''',
    'curl': 'while test "$1" != -o; do shift; done; cp "$R/${3##*/}" "$2"',
}


# The Go suite tests the actual Linux exchange. Here the stand-in also
# lets the installer exercise a filesystem that rejects it.
AGENT = b"""#!/bin/sh
set -eu
case "$1" in
    status) cat "$R/identity"; exit 0 ;;
    --tswg-status)
        if test -e "$R/no-exit"; then echo policy=no_exit_selected
        else
            echo exit_node=online
            if test -f "$R/age"; then cat "$R/age"; else echo last_handshake=3s; fi
            echo policy=verified
        fi
        exit 0 ;;
esac
test "$1" = --tswg-exchange
test ! -e "$R/no-exchange"
cd "$R/usr/libexec"
mv tswg temp
mv tswg.previous tswg
mv temp tswg.previous
"""


SERVICE = """#!/bin/sh
set -eu
echo "$1" >> "$R/actions"
case "$1" in
    stop)
        if test -e "$R/disconnect"; then touch "$R/stopping"; /bin/sleep 1; fi
        test ! -f "$R/stuck" || exit 1
        rm -f "$R/sys/class/net/tailscale0"
        test ! -f "$R/stop-error" ;;
    start)
        if test -f "$R/fail-start"; then rm "$R/fail-start"; exit 1; fi
        echo Running >"$R/identity"
        echo private-node >>"$R/identity"
        if test ! -f "$R/no-exit"; then echo private-exit >>"$R/identity"; fi
        if test -f "$R/changed"; then rm "$R/changed"; echo wrong >"$R/identity"; fi
        touch "$R/sys/class/net/tailscale0"
        echo firewall >"$R/table"
        sha256sum "$R/table" | awk '{print $1,"live"}' >"$R/var/run/tswg.firewall"
        echo ' elements = { "tailscale0" }' >>"$R/table" ;;
esac
"""


class RouterTest(unittest.TestCase):
    def put(self, name, contents='', mode=0o644):
        f = self.root / name
        f.parent.mkdir(exist_ok=True, parents=True)
        f.write_text(contents)
        f.chmod(mode)
        return f

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.env = dict(os.environ, R=str(self.root), PATH=f"{self.root}/bin:" + os.environ['PATH'])
        for cmd, body in TOOLS.items():
            self.put('bin/' + cmd, '#!/bin/sh\nset -eu\n' + body + '\n', 0o755)
        for d in ['usr/libexec', 'sys/class/net', 'sys/module', 'var/run']:
            (self.root / d).mkdir(parents=True)
        t = build.load_target('gl-mg1300/1087')
        for name, key in [('tmp/sysinfo/board_name', 'board'), ('etc/glversion', 'firmware'),
                          ('etc/version.type', 'channel'), ('etc/version.build', 'build')]:
            self.put(name, t[key])
        self.put('usr/lib/opkg/info/kernel.control',
                 f"Package: kernel\nArchitecture: {t['arch']}\nVersion: {t['abi']}\n")
        self.put('usr/lib/opkg/status', 'test')
        self.put('usr/lib/opkg/info/kernel.list')
        self.put('proc/self/mountinfo')
        self.put('proc/meminfo', 'MemAvailable: 99000 kB')
        self.put('proc/sys/kernel/tainted', '0')
        self.put('proc/sys/kernel/modules_disabled', '0')
        self.put('enabled', '0')
        for name in t['gl_files']:
            self.put(name[1:])
            t['gl_files'][name] = sha256(b'').hexdigest()
        self.service = self.put('etc/init.d/tailscale', SERVICE, 0o755)
        t['gl_files']['/etc/init.d/tailscale'] = sha256(SERVICE.encode()).hexdigest()
        t['gl_files']['/usr/bin/gl_tailscale'] = [sha256(x).hexdigest() for x in (b'', b'stock')]
        for mod in t['crypto']:
            self.put('lib/modules/' + t['kernel'] + '/' + mod['module'] + '.ko')
            mod['sha256'] = sha256(b'').hexdigest()
        self.put('etc/rc.d/S80tailscale').unlink()
        (self.root / 'etc/rc.d/S80tailscale').symlink_to('../init.d/tailscale')
        self.original = self.put('usr/sbin/tailscaled', '#!/bin/sh\necho 1.2.3\n', 0o755)
        (self.root / 'usr/sbin/tailscale').symlink_to(self.original)
        self.put('etc/tailscale/tailscaled.state', 'private-original')
        self.base = self.root / 'usr/libexec/tswg'
        self.cli = self.root / 'usr/sbin/tswg'
        for key in ('module', 'daemon', 'agent'):
            t[key + '_sha256'] = sha256(AGENT if key == "agent" else key.encode()).hexdigest()
        render = build.render

        def isolated(*args, **kwargs):
            script = render(*args, **kwargs)
            return re.sub(r'(?<![\w}])/(?:etc|usr|tmp|lib|var|sys|proc|rom)/',
                          lambda m: str(self.root) + m[0], script)

        with patch.object(build, 'render', isolated), redirect_stdout(StringIO()):
            self.pkg = build.build(t, b'module', b'daemon', AGENT, self.root / t['asset'])
            self.script = self.put('install.sh', build.bootstrap([(t, self.pkg)]))

    def call(self, *args, data=None, ok=True):
        proc = subprocess.run(['sh', *args], env=self.env, cwd=self.root, input=data,
                              capture_output=True, start_new_session=True, timeout=15)
        output = (proc.stdout + proc.stderr).decode()
        self.assertEqual(proc.returncode == 0, ok, output)
        self.assertNotIn('private-', output)
        return output

    def previous_install(self):
        self.call(self.script, 'install', '--yes')
        script = self.base / 'tswg'
        script.write_text(script.read_text().replace(build.TAG, 'v0.1.0-alpha.4'))
        self.saved = self.put('etc/tswg/tailscaled.state', 'private-saved')
        self.previous = self.base.with_name('tswg.previous')
        return script.read_bytes()

    def running(self):
        old = self.previous_install()
        self.call(self.cli, 'enable')
        self.put('enabled', '1')
        self.call(self.service, 'start')
        return old

    def test_active_upgrade(self):
        self.running()
        log = self.call(self.script, 'update', '--yes')
        steps = ('Stopping Tailscale', '[1/3]', '[2/3]', '[3/3]', 'Restarting Tailscale', 'Tunnel restored')
        self.assertEqual(sorted(steps, key=log.index), list(steps))
        self.assertIn('rollback=pending', self.call(self.cli, 'status'))
        self.assertTrue(self.original.samefile(self.base / 'agent'))
        self.assertEqual(self.saved.read_text(), 'private-saved')
        self.assertEqual((self.root/'enabled').read_text().strip(), '1')
        self.call(self.cli, 'confirm')

    def test_active_without_exit(self):
        self.put('stop-error')
        self.put('no-exit')
        self.running()
        self.call(self.script, 'update', '--yes')
        self.assertIn('policy=no_exit_selected', self.call(self.cli, 'status'))
        self.put('no-route')
        self.call(self.cli, 'confirm')

    def test_confirm_health(self):
        self.running()
        self.call(self.script, 'update', '--yes')
        for age in ('unknown', '86400s', '181s', 'invalid'):
            marker = self.put('age', f'last_handshake={age}\n')
            self.assertIn('Tunnel not verified', self.call(self.cli, 'confirm', ok=False))
            marker.unlink()
        route = self.put('no-route')
        self.call(self.cli, 'confirm', ok=False)
        route.unlink()
        table = self.root/'table'
        saved = table.read_bytes()
        table.unlink()
        self.assertIn('firewall=unknown', self.call(self.cli, 'status'))
        self.call(self.cli, 'confirm', ok=False)
        table.write_bytes(b'firewall\n')
        self.assertIn('grants=closed', self.call(self.cli, 'status'))
        self.call(self.cli, 'confirm', ok=False)
        table.write_bytes(saved)
        self.assertTrue(self.previous.exists())
        self.put('age', 'last_handshake=180s\n')
        self.call(self.cli, 'confirm')

    def test_restored_exit_health(self):
        old = self.running()
        self.put('bin/seq', '#!/bin/sh\necho 1\n', 0o755)
        age = self.put('age', 'last_handshake=86400s\n')
        log = self.call(self.script, 'update', '--yes', ok=False)
        self.assertIn('Previous service restarted', log)
        self.assertEqual(old, self.cli.read_bytes())
        age.unlink()
        self.put('no-route')
        log = self.call(self.script, 'update', '--yes', ok=False)
        self.assertIn('Automatic recovery failed', log)
        self.assertNotIn('Previous service restarted', log)
        self.assertEqual(old, self.cli.read_bytes())

    def test_tainted_active_kernel(self):
        self.running()
        for flags in ('1', '512', '4096', '4097', 'unknown'):
            self.put('proc/sys/kernel/tainted', flags)
            self.assertIn('Kernel tainted', self.call(self.script, 'update', '--yes', ok=False))
        self.assertFalse(self.previous.exists())
        self.assertEqual((self.root/'actions').read_text(), 'start\n')

    def test_restore_active(self):
        old = self.running()
        for failure in ('interrupt', 'busy', 'no-exchange', 'fail-start', 'changed'):
            with self.subTest(failure=failure):
                marker = self.put(failure)
                log = self.call(self.script, 'update', '--yes', ok=False)
                self.assertIn('Restoring the previous version', log)
                self.assertIn('Previous service restarted', log)
                self.assertEqual(old, self.cli.read_bytes())
                self.assertTrue(self.original.samefile(self.base / 'agent'))
                self.assertEqual((self.root/'enabled').read_text().strip(), '1')
                self.assertTrue((self.root/'sys/class/net/tailscale0').exists())
                self.assertFalse(self.previous.exists())
                marker.unlink(missing_ok=True)

    def test_disconnect_while_stopping(self):
        self.disconnect_update(fail_start=True)

    def test_disconnect_and_finish(self):
        self.disconnect_update(fail_start=False)

    def disconnect_update(self, fail_start):
        starts = 3 if fail_start else 2
        expected = 'v0.1.0-alpha.4' if fail_start else build.TAG
        self.running()
        self.put('disconnect')
        if fail_start:
            self.put('fail-start')
        pid, fd = pty.fork()
        if not pid:
            os.chdir(self.root)
            os.execve('/bin/sh', ['sh', self.script, 'update', '--yes'], self.env)
        try:
            output = b''
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline and not (self.root/'stopping').exists():
                if select.select([fd], [], [], .05)[0]:
                    data = os.read(fd, 4096)
                    if not data:
                        break
                    output += data
            self.assertTrue((self.root/'stopping').exists(), output[-250:])
        finally:
            os.close(fd)
            os.waitpid(pid, 0)
        for _ in range(500):
            if (self.root/'actions').read_text().count('start') == starts and (self.root/'table').exists():
                break
            time.sleep(.02)
        self.assertIn('package=' + expected, self.call(self.cli, 'status'))
        self.assertEqual((self.root/'enabled').read_text().strip(), '1')
        self.assertEqual((self.root/'actions').read_text().count('start'), starts)
        self.assertTrue(self.original.samefile(self.base / 'agent'))

    def test_stuck_service(self):
        old = self.running()
        self.put('stuck')
        self.call(self.script, 'update', '--yes', ok=False)
        self.assertEqual((self.root/'enabled').read_text().strip(), '1')
        self.assertEqual(old, self.cli.read_bytes())
        self.assertTrue(self.original.samefile(self.base / 'agent'))

    def test_pending_settings(self):
        self.running()
        self.put('pending')
        self.assertIn('pending GL', self.call(self.script, 'update', '--yes', ok=False))
        self.assertEqual((self.root/'actions').read_text(), 'start\n')

    def test_auto_installer(self):
        self.put('rom/usr/sbin/tailscaled', 'stock')
        self.previous_install()
        self.assertIn('update --yes', self.call(self.script, '--yes', ok=False))
        self.assertIn('No controlling terminal', self.call(self.script, ok=False))
        self.call(self.script, 'update', '--yes')
        self.assertIn('pending update', self.call(self.script, ok=False))
        self.call(self.cli, 'enable')
        self.call(self.cli, 'confirm', ok=False)
        self.put('enabled', '1')
        self.call(self.service, 'start')
        self.call(self.cli, 'confirm')
        self.put('enabled', '0')
        self.call(self.service, 'stop')
        self.pkg.unlink()
        self.assertIn('Already up to date', self.call(self.script))
        self.assertIn('Already up to date', self.call(self.cli, 'update'))

    def test_update_and_rollback(self):
        old = self.previous_install()
        self.call(self.cli, 'enable')
        self.call(self.script, 'update', '--yes', ok=False)
        self.call(self.cli, 'disable')
        self.call(self.script, 'update', '--yes')
        self.assertIn('rollback=pending', self.call(self.cli, 'status'))
        self.call(self.cli, 'uninstall', ok=False)
        self.call(self.cli, 'confirm', ok=False)
        self.call(self.cli, 'enable')
        self.call(self.cli, 'rollback', ok=False)
        self.call(self.cli, 'disable')
        self.call(self.cli, 'rollback')
        self.assertEqual(old, self.cli.read_bytes())
        self.assertFalse(self.previous.exists())
        self.assertEqual(self.saved.read_text(), 'private-saved')
        self.call(self.cli, 'enable')

    def test_update_confirm(self):
        self.previous_install()
        self.call(self.script, 'update', '--yes')
        self.call(self.cli, 'enable')
        self.call(self.cli, 'confirm', ok=False)
        self.put('enabled', '1')
        self.call(self.service, 'start')
        self.call(self.cli, 'confirm')
        self.put('enabled', '0')
        self.call(self.service, 'stop')
        self.assertFalse(self.previous.exists())
        self.assertEqual(self.saved.read_text(), 'private-saved')
        self.call(self.cli, 'disable')
        self.assertIn('Already up to date', self.call(self.script, 'update', '--yes'))
        self.call(self.cli, 'uninstall')

    def test_update_failures(self):
        old = self.previous_install()
        for failure in ['interrupt', 'no-exchange']:
            marker = self.put(failure)
            self.call(self.script, 'update', '--yes', ok=False)
            marker.unlink()
            self.assertEqual(self.cli.read_bytes(), old)
            self.assertFalse(self.previous.exists())
        self.put('bin/df', '#!/bin/sh\necho "disk 100000 0 20000"\n', 0o755)
        self.assertIn('free flash', self.call(self.script, 'update', '--yes', ok=False))
        self.assertEqual(self.cli.read_bytes(), old)

    def test_update_entrypoint(self):
        self.previous_install()
        # The fixture's curl supplies this release and its matching bootstrap.
        self.assertIn('No controlling terminal', self.call(self.cli, 'update', ok=False))
        self.assertFalse(self.previous.exists())
        self.assertFalse(list((self.root / 'tmp').glob('tswg-update.*')))
        extra = self.put('usr/libexec/tswg/unrelated', 'keep')
        self.assertIn('Unexpected file', self.call(self.script, 'update', '--yes', ok=False))
        self.assertEqual(extra.read_text(), 'keep')

    def test_recover_exchange_boundaries(self):
        original = self.previous_install()
        self.call(self.script, 'update', '--yes')
        self.assertIn('Update pending', self.call(self.cli, 'recover'))
        # Before activation and immediately after rollback the trees are identical.
        self.call(self.base / 'agent', '--tswg-exchange')
        self.assertIn('rollback=incomplete', self.call(self.cli, 'status'))
        self.call(self.script, 'recover')
        self.call(self.script, 'recover')
        self.assertFalse(self.previous.exists())
        self.assertEqual(self.cli.read_bytes(), original)
        self.call(self.script, 'update', '--yes')
        self.previous.rename(self.root/'already-removed')
        self.assertIn('no longer available', self.call(self.cli, 'recover'))
        self.call(self.cli, 'recover')
        self.assertFalse((self.base/'.rollback').exists())
        self.assertEqual(self.saved.read_text(), 'private-saved')

    def test_recovery_preserves_ambiguous_files(self):
        self.previous_install()
        self.call(self.script, 'update', '--yes')
        self.call(self.base / 'agent', '--tswg-exchange')
        marker = self.previous/'.rollback'
        saved = marker.read_bytes()
        marker.write_text('unknown')
        self.call(self.script, 'recover', ok=False)
        self.assertEqual(marker.read_text(), 'unknown')
        marker.write_bytes(saved)
        (self.previous/'.installed').write_bytes(b'')
        self.assertIn('preserved', self.call(self.script, 'recover'))
        retained, = self.base.parent.glob('.tswg-saved.*/package')
        self.assertEqual((retained/'.rollback').read_bytes(), saved)
        self.assertTrue(self.cli.exists())

    def test_uninstall_preflight(self):
        self.previous_install()
        self.call(self.cli, 'enable')
        extra = self.base/'unrelated'
        extra.write_text('keep')
        self.call(self.cli, 'uninstall', ok=False)
        self.assertEqual(extra.read_text(), 'keep')
        extra.unlink()
        (self.base/'NOTICE').unlink()
        self.call(self.cli, 'uninstall', ok=False)
        (self.base/'NOTICE').symlink_to(self.saved)
        self.call(self.cli, 'uninstall', ok=False)
        self.assertIn('provider=alpha\nboot=on', self.call(self.cli, 'status'))
        self.assertEqual(self.saved.read_text(), 'private-saved')

    def test_interrupted_uninstall(self):
        self.previous_install()
        stub = self.put('bin/rm', """#!/bin/sh
case "$*" in
    *tswg.removing/NOTICE*) /bin/rm "$R/usr/libexec/tswg.removing/agent"; exit 1 ;;
esac
exec /bin/rm "$@"
""", 0o755)
        self.call(self.cli, 'uninstall', ok=False)
        stub.unlink()
        self.assertFalse(self.base.exists())
        self.assertTrue(self.cli.is_symlink())
        self.call(self.script, 'recover')
        self.call(self.script, 'recover')
        self.assertFalse(self.cli.is_symlink())
        self.call(self.script, 'install', '--yes')
        self.assertEqual(self.saved.read_text(), 'private-saved')
        self.assertEqual((self.root/'etc/tailscale/tailscaled.state').read_text(), 'private-original')

    def test_inactive_original_checksum(self):
        self.previous_install()
        self.call(self.cli, 'enable')
        self.call(self.cli, 'disable')
        baseline = (self.base/'.original').read_bytes()
        self.original.write_text('#!/bin/sh\necho 2.0.0\n')
        self.call(self.script, 'update', '--yes')
        self.assertIn('original tailscaled changed', self.call(self.cli, 'enable'))
        self.assertEqual((self.base/'.original').read_bytes(), baseline)
        self.call(self.cli, 'disable')
        self.call(self.cli, 'rollback')
        self.assertEqual((self.base/'.original').read_bytes(), baseline)

    def test_active_original_checksum(self):
        self.running()
        baseline = (self.base/'.original').read_bytes()
        self.put('covered', '#!/bin/sh\necho 2.0.0\n', 0o755)
        log = self.call(self.script, 'update', '--yes')
        self.assertIn('original tailscaled changed', log)
        self.assertEqual((self.previous/'.original').read_bytes(), baseline)
        self.call(self.cli, 'confirm')
        self.assertEqual((self.base/'.original').read_bytes(), baseline)
        self.put('enabled', '0')
        self.call(self.service, 'stop')
        self.assertIn('original tailscaled changed', self.call(self.cli, 'disable'))

    def test_boot_fallback_warning(self):
        self.call(self.script, 'install', '--yes')
        self.call(self.cli, 'enable')
        self.call(self.cli, 'detach')
        self.assertIn('warning=boot_provider_mismatch', self.call(self.cli, 'status'))

    def test_install_preserves_orphaned_backup(self):
        saved = self.put('usr/libexec/tswg.previous/NOTICE', 'keep')
        self.assertIn('pending update', self.call(self.script, 'install', '--yes', ok=False))
        self.assertEqual(saved.read_text(), 'keep')
        self.assertFalse(self.base.exists())

    def test_rollback_integrity(self):
        self.previous_install()
        self.call(self.script, 'update', '--yes')
        (self.previous / 'tswgd').write_text('changed')
        self.assertIn('Rollback package changed', self.call(self.cli, 'rollback', ok=False))
        self.assertIn(build.TAG, self.call(self.cli, 'status'))
        self.assertTrue(self.previous.exists())

    def test_stock(self):
        link = self.root / 'usr/sbin/tailscale'
        link.unlink()
        link.symlink_to('tailscaled')
        self.put('usr/bin/gl_tailscale', 'stock')
        (self.root / 'enabled').unlink()
        out = self.call(self.script, 'check')
        self.assertIn('GL.iNet kill switch: Default', out)
        self.put('native', '0')
        self.put('block')
        self.assertIn('GL.iNet kill switch: Off (LAN block active)', self.call(self.script, 'check'))
        link.unlink()
        link.symlink_to('./tailscaled')
        self.assertIn('multicall', self.call(self.script, 'check', ok=False))

    def test_lan_rule(self):
        self.call(self.pkg, 'install', '--yes')
        rule = self.put('rule', 'foreign')
        self.assertIn('5100', self.call(self.cli, 'enable', ok=False))
        self.assertEqual(rule.read_text(), 'foreign')
        self.assertFalse((self.root / 'sys/module/tswg').exists())
        rule.unlink()
        self.call(self.cli, 'enable')
        self.assertEqual(rule.read_text().strip(), 'pref 5100 iif lo from 192.168.9.1 '
                         'to 192.168.9.0/24 lookup main suppress_prefixlength 0')
        self.assertIn('lan=protected', self.call(self.cli, 'status'))
        self.call(self.cli, 'detach')
        self.assertFalse(rule.exists())
        baseline = (self.base / '.original').read_bytes()
        self.original.write_text('#!/bin/sh\necho updated\n')
        self.call(self.cli, 'attach')
        self.assertEqual((self.base / '.original').read_bytes(), baseline)
        self.assertIn('changed', self.call(self.cli, 'disable'))
        self.assertFalse(rule.exists())

    def test_lan_rule_replaced(self):
        self.call(self.pkg, 'install', '--yes')
        self.call(self.cli, 'enable')
        rule = self.root/'rule'
        self.put('address', '192.168.9.2')
        self.assertIn('lan=stale', self.call(self.cli, 'status'))
        self.call(self.cli, 'disable')
        self.assertFalse(rule.exists())
        self.call(self.cli, 'enable')
        rule.unlink()
        self.assertIn('lan=missing', self.call(self.cli, 'status'))
        other = '5100: from 192.168.9.2 to 192.168.9.0/24 iif lo lookup main suppress_prefixlength 1'
        rule.write_text(other)
        self.assertIn('lan=foreign', self.call(self.cli, 'status'))
        error = self.put('rule-error')
        self.assertIn('lan=unknown', self.call(self.cli, 'status'))
        self.call(self.cli, 'disable', ok=False)
        self.assertIn('boot=off', self.call(self.cli, 'status'))
        error.unlink()
        self.assertIn('left untouched', self.call(self.cli, 'disable'))
        self.call(self.cli, 'disable')
        self.assertEqual(rule.read_text(), other)

    def test_boot_prevents_original_start(self):
        self.call(self.pkg, 'install', '--yes')
        self.call(self.cli, 'enable')
        self.call(self.cli, 'detach')
        self.put('enabled', '1')
        start = '. "$R/etc/init.d/tswg"; start'
        for name in ('usr/bin/gl_tailscale', 'sys/module/tswg', 'rule'):
            with self.subTest(failure=name):
                blocker = self.put(name, 'incompatible')
                self.call('-c', start, ok=False)
                # Simulate the subsequent S80 enabled check.
                self.call('-c', 'if [ "$(uci -q get tailscale.settings.enabled)" = 1 ]; then "$R/etc/init.d/tailscale" start; fi')
                self.assertFalse((self.root/'actions').exists())
                self.assertIn('paused', (self.root/'boot-log').read_text())
                self.assertIn('warning=boot_provider_mismatch', self.call(self.cli, 'status'))
                blocker.unlink()
                if name.startswith('usr/'):
                    self.put(name)
                self.put('enabled', '1')
        self.call('-c', start)
        self.assertEqual((self.root/'enabled').read_text(), '1')
        self.assertIn('provider=alpha', self.call(self.cli, 'status'))

    def test_summary(self):
        self.assertIn('Original: Unknown', self.call(self.pkg, 'check'))
        self.put('rom/usr/sbin/tailscaled', self.original.read_text())
        self.assertIn('Stock (matches ROM)', self.call(self.script, 'check'))
        self.original.write_text('#!/bin/sh\necho 1.2.3-tiny.by.admon.12\necho private-token\n')
        self.put('etc/init.d/ts-fix', '', 0o755)
        self.put('etc/config/ts-fix', 'private-config')
        self.put('etc/crontabs/root', '0 3 * * * /sbin/update-tailscale --private-token')
        out = self.call(self.script, 'check', '-', data=self.pkg.read_bytes())
        for text in ['Admon: Branded build', 'Original: Unknown', 'gl-tailscale-fix: Present',
                     'Possible scheduled update', 'Kill switch: On', 'Follow exit node: Off', 'partial']:
            self.assertIn(text, out)
        self.assertFalse(self.base.exists())
        self.assertFalse((self.root / 'etc/tswg').exists())

    def test_download_released_before_confirmation(self):
        # Model tmpfs pressure only when both the download and extracted IPKs exist.
        self.put('bin/awk', """#!/bin/sh
if test "$2" = "$R/proc/meminfo"; then
    for bundle in "$R"/tmp/tswg-download.*/package.run; do
        for ipk in "$R"/tmp/tswg-package.*/*.ipk; do
            if test -f "$bundle" && test -f "$ipk"; then echo 28000; exit; fi
        done
    done
fi
exec /usr/bin/awk "$@"
""", 0o755)
        output = self.call(self.script, 'install', self.pkg, ok=False)
        self.assertIn('No controlling terminal', output)
        self.assertIn('Available RAM: 99000 KiB', output)
        self.assertTrue(self.pkg.exists())
        self.assertFalse(list((self.root / 'tmp').glob('tswg-*')))

    def test_ram_guard(self):
        self.put('proc/meminfo', 'MemAvailable: 34000 kB')
        output = self.call(self.script, 'check', ok=False)
        self.assertIn('Available RAM: 34000 KiB', output)
        self.assertNotIn('Checks passed', output)
        self.put('proc/meminfo', 'MemAvailable: 48000 kB')
        self.put('bin/flock', '#!/bin/sh\necho "MemAvailable: 32000 kB" >"$R/proc/meminfo"\n', 0o755)
        output = self.call(self.script, 'install', '--yes', ok=False)
        self.assertIn('Available RAM: 32000 KiB', output)
        self.assertFalse(self.base.exists())

    def test_confirmation(self):
        self.assertIn('No controlling terminal', self.call(self.script, 'install', '-',
                      data=self.pkg.read_bytes(), ok=False))
        for reply in [b'\n', b'n\n', b'y\n']:
            status = self.interactive('cat install.sh | sh', reply)
            self.assertEqual(self.base.exists(), status == 0)
            self.assertEqual((self.root / 'etc/tswg').exists(), status == 0)

    def interactive(self, command, reply):
        pid, fd = pty.fork()
        if not pid:
            os.chdir(self.root)
            os.execve('/bin/sh', ['sh', '-c', command], self.env)
        os.write(fd, reply)
        output = b''
        try:
            while select.select([fd], [], [], 10)[0]:
                data = os.read(fd, 4096)
                if not data:
                    break
                output += data
        except OSError:
            pass  # Linux returns EIO when the last slave closes.
        finally:
            os.close(fd)
            _, status = os.waitpid(pid, 0)
        self.assertEqual(output.count(b'Continue? [y/N]'), 1, output)
        self.assertEqual(status == 0, reply == b'y\n', output)
        return status

    def test_interactive_update(self):
        self.running()
        self.interactive('sh "$R/usr/sbin/tswg" update', b'n\n')
        self.assertEqual((self.root/'actions').read_text(), 'start\n')
        self.interactive('sh "$R/usr/sbin/tswg" update', b'y\n')
        self.assertIn('rollback=pending', self.call(self.cli, 'status'))
        self.assertEqual((self.root/'actions').read_text(), 'start\nstop\nstart\n')

    def test_internal_guards(self):
        self.put('etc/version.build', '1088')
        self.assertIn('requires', self.call(self.pkg, 'install', '--yes', ok=False))
        self.put('etc/version.build', '1087')
        self.put('enabled', '1')
        self.assertIn('Turn off', self.call(self.pkg, 'install', '--yes', ok=False))
        self.put('enabled', '0')
        self.put('usr/bin/gl_tailscale', 'changed')
        self.assertIn('Restore', self.call(self.pkg, 'install', '--yes', ok=False))
        self.put('usr/bin/gl_tailscale')
        for key in ['port', 'state_file']:
            arg = self.put(key, 'other')
            self.assertIn('Restore GL defaults', self.call(self.pkg, 'install', '--yes', ok=False))
            arg.unlink()
        bad = self.root / 'broken.run'
        bad.write_bytes(self.pkg.read_bytes()[:-1])
        self.call(bad, 'install', '--yes', ok=False)
        self.put('interrupt')
        self.call(self.pkg, 'install', '--yes', ok=False)
        self.assertFalse(self.base.exists())
        self.assertFalse(self.cli.exists())
        self.assertFalse(list(self.base.parent.iterdir()))
        self.assertFalse((self.root / 'etc/tswg').exists())

    def test_restore_guards(self):
        self.call(self.pkg, 'install', '--yes')
        self.put('proc/self/mountinfo', f'1 2 3 4 {self.original}\n')
        self.call(self.cli, 'enable', ok=False)
        self.assertFalse((self.base / '.original').exists())
        self.put('proc/self/mountinfo')
        self.put('usr/libexec/tswg/NOTICE', 'tampered')
        self.call(self.cli, 'enable', ok=False)
        self.assertFalse((self.base / '.original').exists())
        self.call(self.cli, 'uninstall')
        self.assertFalse((self.root / 'etc/tswg').exists())

    def test_firewall_state(self):
        self.call(self.pkg, 'install', '--yes')
        self.call(self.cli, 'enable')
        stopped = self.call(self.cli, 'status')
        self.assertIn(f'package={build.TAG}\nprofile=gl-mg1300/1087', stopped)
        self.assertIn('firewall=inactive', stopped)
        link = self.put('sys/class/net/tailscale0')
        self.assertIn('grants=unknown', self.call(self.cli, 'status'))
        self.assertIn('exit_node=online', self.call(self.cli, 'status'))
        rules = 'table inet tswg_alpha {\n chain inbound { counter drop }\n}\n'
        digest = sha256(rules.encode()).hexdigest()
        state = self.put('var/run/tswg.firewall', digest + ' live\n')
        table = self.put('table', rules)
        self.assertIn('grants=closed', self.call(self.cli, 'status'))
        live = rules.replace(' chain', ' elements = { "tailscale0" }\n chain')
        table.write_text(live)
        self.assertIn('grants=live', self.call(self.cli, 'status'))
        state.write_text(digest + ' control\n')
        self.assertIn('grants=control', self.call(self.cli, 'status'))
        table.write_text(live.replace('counter drop', ''))
        self.assertIn('firewall=unknown', self.call(self.cli, 'status'))
        link.unlink()
        self.assertIn('Unrecognized', self.call(self.cli, 'uninstall', ok=False))
        self.assertTrue(table.exists())
        state.unlink()
        self.assertIn('firewall=unknown', self.call(self.cli, 'status'))
        state.write_text(digest + ' live\n')
        table.write_text(live)
        self.assertIn('firewall=stale\ngrants=inactive', self.call(self.cli, 'status'))
        table.write_text(rules)
        block = self.put('fail-delete')
        self.call(self.cli, 'disable', ok=False)
        self.assertIn('provider=alpha\nboot=on', self.call(self.cli, 'status'))
        block.unlink()
        self.call(self.cli, 'disable')
        self.assertFalse(table.exists())
        self.assertFalse(state.exists())
        self.call(self.cli, 'enable')

    def test_lifecycle(self):
        self.put('etc/tswg/.alpha-1087')
        files = [self.put('etc/tswg/tailscaled.state', 'private-alpha'),
                 self.root / 'etc/tailscale/tailscaled.state',
                 self.put('etc/config/ts-fix', 'private-config'),
                 self.put('etc/crontabs/root', '0 2 * * * tailscale update')]
        before = [f.read_bytes() for f in files]
        for i in range(2):
            out = self.call(self.script, 'install', '--yes', '-', data=self.pkg.read_bytes())
            self.assertIn('Installed inactive', out)
            for step in ('[1/3]', '[2/3]', '[3/3]', 'Next steps'):
                self.assertIn(step, out)
            self.assertIn('provider=original', self.call(self.cli, 'status'))
            self.assertIn('boot=off', self.call(self.cli, '--help'))
            original = self.original.read_bytes()
            self.call(self.cli, 'enable')
            baseline = (self.base / '.original').read_text()
            self.assertIn(sha256(original).hexdigest(), baseline)
            self.assertIn('1.2.3', baseline)
            self.call(self.cli, 'attach')
            self.assertEqual((self.base / '.original').read_text(), baseline)
            self.assertTrue(self.original.samefile(self.base / 'agent'))
            self.put('enabled', '1')
            link = self.put('sys/class/net/tailscale0')
            self.assertIn('path=kernel', self.call(self.cli, 'status'))
            self.call(self.cli, 'disable', ok=False)
            self.put('enabled', '0')
            link.unlink()
            self.assertIn('path=stopped', self.call(self.cli, 'status'))
            if i:
                original += b'# legitimate update\n'
                (self.root / 'covered').write_bytes(original)
            self.assertIn('changed' if i else 'verified', self.call(self.cli, 'disable'))
            self.assertEqual(self.original.read_bytes(), original)
            self.assertIn('provider=original\nboot=off', self.call(self.cli, 'status'))
            self.call(self.cli, 'uninstall')
            self.assertFalse(self.base.exists())
            self.assertFalse(self.cli.is_symlink())
            self.assertEqual(before, [f.read_bytes() for f in files])
