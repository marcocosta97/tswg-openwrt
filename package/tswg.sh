#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
base=/usr/libexec/tswg
daemon=/usr/sbin/tailscaled
boot=/etc/rc.d/S79tswg
fail() { echo "$*" >&2; exit 1; }
@CHECK@
mounted() { awk '$5=="/usr/sbin/tailscaled" {seen=1} END{exit !seen}' /proc/self/mountinfo; }
ours() { mounted && test "$base/agent" -ef "$daemon"; }
absent() { test ! -e "$1" && test ! -L "$1"; }
disabled() {
    test "$(uci -q get tailscale.settings.enabled)" = 0 || fail 'Turn off Tailscale in GL.iNet first'
    idle
}
check_files() {
    cd "$base"
    sha256sum -c - <<'FILES' >/dev/null
@FILES@
FILES
}
release() {
    for module in tswg libcurve25519_generic; do
        if test -f "/var/run/tswg.$module"; then
            if test -d "/sys/module/$module"; then rmmod "$module" || return 1; fi
            rm -f "/var/run/tswg.$module"
        fi
    done
}
attach() {
    if ours; then test -e /sys/module/tswg; return; fi
    check_board
    idle
    if mounted; then fail 'Another mount owns tailscaled'; fi
    test ! -e /sys/module/tswg
    test ! -L /etc/tswg
    test -d /etc/tswg
    for key in lan_enabled wan_enabled run_exit_node; do
        test "$(uci -q get tailscale.settings.$key || echo 0)" = 0 || fail 'Client mode only'
    done
    check_files
    idle
    if nft list tables | grep -qw tswg_alpha; then fail 'Stale firewall table'; fi
    if test ! -d /sys/module/libchacha20poly1305; then
        insmod /lib/modules/@KERNEL@/libchacha20poly1305.ko
    fi
    trap 'if ! mounted; then release; fi' EXIT
    if test ! -d /sys/module/libcurve25519_generic; then
        insmod /lib/modules/@KERNEL@/libcurve25519-generic.ko
        touch /var/run/tswg.libcurve25519_generic
    fi
    insmod "$base/tswg.ko"
    touch /var/run/tswg.tswg
    test "$(cat /sys/module/tswg/initstate)" = live
    idle
    mount -o bind "$base/agent" "$daemon"
    ours
    trap - EXIT
}
detach() {
    idle
    if mounted; then
        ours || fail 'Refusing to detach a foreign mount'
        umount "$daemon"
    fi
    release
}
usage() {
    echo 'Usage: tswg status|enable|disable|uninstall'
    echo 'Turn off Tailscale in GL.iNet before switching. Example: tswg enable'
    echo 'Then use GL.iNet to sign in and select an exit. Client mode only.'
}
case "${1:-}" in
    -h|--help|help|'') usage; exit 0 ;;
esac
test "$#" = 1 || fail 'Expected a single command'
exec 9>/var/run/tswg-admin.lock
flock -w 3 9 || fail 'Transition in progress'
case "$1" in
    status)
        if ours; then echo 'provider=alpha'; elif mounted; then echo 'provider=unknown'; else echo 'provider=original'; fi
        if test -L "$boot"; then echo boot=on; else echo boot=off; fi
        if ip -d link show tailscale0 2>/dev/null | grep -qw tswg; then
            echo path=kernel
        elif test -e /sys/class/net/tailscale0; then echo path=other; else echo path=stopped; fi
        if nft list set inet tswg_alpha live 2>/dev/null | grep -qw tailscale0; then echo grants=live; else echo grants=closed; fi ;;
    attach) attach ;;
    detach) detach ;;
    enable)
        disabled
        if ! absent "$boot"; then test "$(readlink "$boot")" = ../init.d/tswg; fi
        attach
        if absent "$boot"; then ln -s ../init.d/tswg "$boot" || { detach; exit 1; }; fi ;;
    disable|uninstall)
        disabled
        if ! absent "$boot"; then
            test "$(readlink "$boot")" = ../init.d/tswg
            rm "$boot"
        fi
        detach
        if test "$1" = uninstall; then
            test "$(readlink /usr/sbin/tswg)" = "$base/tswg"
            test "$(readlink /etc/init.d/tswg)" = "$base/init"
            test -f "$base/.installed"
            rm /etc/init.d/tswg /usr/sbin/tswg
            rm "$base/NOTICE" "$base/agent" "$base/tswgd" "$base/tswg.ko" "$base/init" "$base/tswg" "$base/.installed"
            rmdir "$base"
            if test "$(ls -A /etc/tswg)" = .alpha-1087; then
                rm /etc/tswg/.alpha-1087
                rmdir /etc/tswg
            else
                echo 'Preserved identity in /etc/tswg'
            fi
        fi ;;
    *) usage >&2; exit 2 ;;
esac
