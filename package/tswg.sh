#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
@CHECK@
ours() { mounted && test "$base/agent" -ef "$daemon"; }
absent() { test ! -e "$1" && test ! -L "$1"; }
record_original() {
    # Only the uncovered executable may become the baseline.
    test -r /proc/self/mountinfo || fail 'Cannot inspect mounts'
    if mounted || test "$base/agent" -ef "$daemon"; then fail 'Original daemon is covered'; fi
    sha256sum "$daemon" > "$base/.original.tmp"
    version >> "$base/.original.tmp"
    mv "$base/.original.tmp" "$base/.original"
}
verify_original() {
    if test -f "$base/.original"; then
        if ! head -n 1 "$base/.original" | sha256sum -c - >/dev/null 2>&1; then
            echo 'Warning: original tailscaled changed since activation. Check the update before restarting. File left untouched.' >&2
        else
            echo 'Original tailscaled SHA-256 verified'
        fi
    fi
}
check_files() {
    cd "$base"
    sha256sum -c - <<'FILES' >/dev/null
@FILES@
FILES
}
release() {
    for module in tswg @RELEASE_MODULES@; do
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
    test -f /etc/tswg/@MARKER@ && test ! -L /etc/tswg/@MARKER@ || fail 'Missing identity marker'
    check_files
    idle
    if nft list tables | grep -qw tswg_alpha; then fail 'Stale firewall table'; fi
    record_original
    trap 'if ! mounted; then release; fi' EXIT
    release_modules="@RELEASE_MODULES@"
    for pair in @CRYPTO_MODULES@; do
        name=${pair%:*}
        module=${pair#*:}
        if test ! -d "/sys/module/$module"; then
            insmod "/lib/modules/@KERNEL@/$name.ko"
            case " $release_modules " in *" $module "*) touch "/var/run/tswg.$module" ;; esac
        fi
    done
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
    verify_original
    release
}
usage() {
    echo 'Usage: tswg status|enable|disable|uninstall'
    cat <<'HELP'
@USAGE@
HELP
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
            rm -f "$base/.original" "$base/.original.tmp"
            rmdir "$base"
            if test ! -L /etc/tswg && test "$(ls -A /etc/tswg)" = @MARKER@; then
                rm /etc/tswg/@MARKER@
                rmdir /etc/tswg
            else
                echo 'Preserved identity in /etc/tswg'
            fi
        fi ;;
    *) usage >&2; exit 2 ;;
esac
