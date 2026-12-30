# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
@DETECT@
daemon=/usr/sbin/tailscaled
base=/usr/libexec/tswg
boot=/etc/rc.d/S@START@tswg
mounted() { awk '$5=="/usr/sbin/tailscaled" {seen=1} END{exit !seen}' /proc/self/mountinfo; }
version() {
    timeout 5 /usr/sbin/tailscale version 2>/dev/null |
        awk 'NR==1 && /^[0-9]+\.[0-9]+\.[0-9]+[a-zA-Z0-9.+_-]*$/ && length<=80 {print; ok=1} END {if(!ok) print "Unknown"}'
}
check_board() {
    detect
    test "$detected" = '@KEY@' || fail "Package requires @NAME@ (@KEY@). Detected $detected"
    test "$(cat /proc/sys/kernel/modules_disabled)" = 0 || fail 'Kernel module loading disabled'
    case "$(readlink /usr/sbin/tailscale)" in
        "$daemon"|tailscaled) ;;
        *) fail 'Restore the GL multicall layout' ;;
    esac
    test /usr/sbin/tailscale -ef "$daemon" &&
        test -x "$daemon" && test -f "$daemon" && test ! -L "$daemon" ||
        fail 'Restore the GL multicall layout: /usr/sbin/tailscale -> /usr/sbin/tailscaled'
    test /etc/rc.d/S80tailscale -ef /etc/init.d/tailscale ||
        fail 'Restore the GL S80tailscale startup link'
    for tool in flock nft ip ipcalc.sh uci mount umount insmod rmmod sha256sum pidof timeout; do
        command -v "$tool" >/dev/null || fail "Missing required command: $tool"
    done
    gl_digest=$(sha256sum /usr/bin/gl_tailscale)
    case "${gl_digest%% *}" in
        @GL_HASHES@) ;;
        *) fail 'Restore a supported GL.iNet gl_tailscale script' ;;
    esac
    sha256sum -c - <<'PINS' >/dev/null || fail 'Restore the matching GL service files and crypto modules'
@PINS@
PINS
    for key in lan_enabled wan_enabled run_exit_node; do
        test "$(uci -q get tailscale.settings.$key || echo 0)" = 0 ||
            fail 'Client mode only. Turn off LAN/WAN sharing and exit node advertising.'
    done
    test "$(uci -q get tailscale.settings.port || echo 41641)" = 41641 &&
        test "$(uci -q get tailscale.settings.state_file || echo /etc/tailscale/tailscaled.state)" = /etc/tailscale/tailscaled.state ||
        fail 'Restore GL defaults for port 41641 and state file /etc/tailscale/tailscaled.state'
}
idle() {
    test -z "$(pidof tailscaled tswgd || :)" &&
        test ! -e /sys/class/net/tailscale0 &&
        test ! -e /sys/class/net/tailscale0-svc &&
        test ! -S /var/run/tailscale/tailscaled.sock ||
        fail 'Wait for Tailscale to stop in the GL.iNet panel'
}
disabled() {
    # Factory config omits enabled. Match the init script's default only for a valid section.
    test "$(uci -q get tailscale.settings)" = settings || fail 'Missing GL Tailscale settings'
    test "$(uci -q get tailscale.settings.enabled || echo 0)" = 0 || fail 'Turn off Tailscale in the GL.iNet panel first'
    idle
}

absent() { test ! -e "$1" && test ! -L "$1"; }
previous=$base.previous
removing=$base.removing
# Only exchange complete, local packages. No account files belong in either tree.
package_tree() {
    test -d "$1" && test ! -L "$1" || fail 'Expected a local tswg directory'
    for file in .installed NOTICE agent init tswg tswg.ko tswgd; do
        test -f "$1/$file" && test ! -L "$1/$file" || fail "Invalid package file: $file"
    done
    # Alpha 4 shipped an empty .installed marker. Read its literal status
    # fields without executing the previous script under the admin lock.
    test "$(sed -n 's/^[[:space:]]*echo profile=//p' "$1/tswg")" = '@NAME@' ||
        fail 'Incompatible package profile'
    package_entries "$1"
    if test "$1" = "$previous" && test "${2:-}" != candidate; then
        absent "$1/.rollback" || fail 'Unexpected rollback marker'
    fi
}
package_entries() {
    for path in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        if test ! -e "$path" && test ! -L "$path"; then continue; fi
        case "${path##*/}" in
            .installed|NOTICE|agent|init|tswg|tswg.ko|tswgd|.original|.rollback)
                test -f "$path" && test ! -L "$path" || fail 'Invalid package entry' ;;
            *) fail 'Unexpected file in tswg directory' ;;
        esac
    done
}
update_ready() {
    disabled
    test ! -e "$boot" && test ! -L "$boot" && test ! -e /sys/module/tswg ||
        fail 'Run tswg disable before changing packages'
    test -r /proc/self/mountinfo || fail 'Cannot inspect mounts'
    if mounted; then fail 'Restore the original provider first'; fi
    installed_tree
}
installed_tree() {
    test "$(readlink /usr/sbin/tswg)" = "$base/tswg" &&
        test "$(readlink /etc/init.d/tswg)" = "$base/init" || fail 'Unexpected tswg links'
    package_tree "$base"
}
package_digest() {
    (cd "$1" && sha256sum NOTICE agent init tswg tswg.ko tswgd)
}
