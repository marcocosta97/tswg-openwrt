#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
@CHECK@
@SUMMARY@
action=${1-check}
case "$action" in
    -h|--help|help)
        echo "Usage: sh $0 check | install [--yes]"
        echo "Example: sh $0 check  (router checks and internal package digests only)"
        echo "Example: sh $0 install  (install inactive, --yes skips only confirmation)"
        exit 0 ;;
    check) test "$#" -le 1 || exit 2 ;;
    install) test "$#" = 1 || { test "$#" = 2 && test "$2" = --yes; } || exit 2 ;;
    *) exit 2 ;;
esac
preflight() {
    check_board
    disabled
    test -r /proc/self/mountinfo || fail 'Cannot inspect mounts'
    if mounted; then fail 'Restore the original tailscaled mount first'; fi
    test "$(cat /proc/sys/kernel/tainted)" = 0 || fail 'Kernel tainted. Reboot into stock firmware first.'
    for path in "$base" /usr/sbin/tswg /etc/init.d/tswg "$boot" /sys/module/tswg /lib/modules/@KERNEL@/tswg.ko; do
        if test -e "$path" || test -L "$path"; then fail "Conflict at $path. Disable and uninstall the previous add-on first."; fi
    done
    test ! -L /etc/tswg || fail 'Unexpected identity symlink'
    if test -e /etc/tswg; then
        test -f /etc/tswg/@MARKER@ && test ! -L /etc/tswg/@MARKER@ || fail 'Unrecognized /etc/tswg. Preserve it and inspect before retrying.'
    fi
    df -k /usr/libexec | awk 'END {exit !($4>@FLASH_KIB@)}' || fail 'Need over @FLASH_KIB@ KiB free flash'
    awk '/^MemAvailable:/ {ok=$2>@RAM_KIB@} END {exit !ok}' /proc/meminfo || fail 'Need over @RAM_KIB@ KiB available RAM'
    test -s /usr/lib/opkg/status || fail 'Missing opkg database'
    command -v opkg >/dev/null || fail 'Restore the opkg database and tools'
}
preflight
summary
offset=@OFFSET@
tmp=$(mktemp -d /tmp/tswg-package.XXXXXX)
stage=
publishing=
# shellcheck disable=SC2329 # EXIT trap
cleanup() {
    if test -n "$publishing"; then
        for link in /usr/sbin/tswg /etc/init.d/tswg; do
            case "$(readlink "$link" || :)" in "$base/tswg"|"$base/init") rm "$link" ;; esac
        done
        if test -e "$base/.installed"; then mv "$base" "$stage/failed"; fi
    fi
    rm -rf "$tmp"
    if test -n "$stage"; then rm -rf "$stage"; fi
}
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
tail -c "+$offset" "$0" | head -c @KMOD_SIZE@ >"$tmp/@KMOD@"
tail -c "+$((offset + @KMOD_SIZE@))" "$0" >"$tmp/@USER@"
(cd "$tmp" && sha256sum -c - <<'PINS'
@ARCHIVES@
PINS
)
echo '@NAME@ preflight passed'
test "$action" = install || exit 0
if test "${2:-}" != --yes; then
    if ! ( : </dev/tty ) 2>/dev/null; then
        fail 'No controlling terminal. Use ssh -t with a local file, or explicitly pass install --yes.'
    fi
    printf 'Continue? [y/N] '
    IFS= read -r reply </dev/tty || fail 'Cancelled'
    case "$reply" in y|Y|yes|Yes|YES) ;; *) fail 'Cancelled' ;; esac
fi
exec 9>/var/run/tswg-admin.lock
flock -w 3 9 || fail 'Transition in progress'
preflight
stage=$(mktemp -d /usr/libexec/.tswg.XXXXXX)
mkdir -p "$stage/usr/libexec/tswg" "$stage/var/lock" "$stage/var/opkg-lists" "$stage/usr/lib/opkg/info" "$stage/etc/opkg" "$stage/tmp"
cp /usr/lib/opkg/status "$stage/usr/lib/opkg/status"
cp /usr/lib/opkg/info/*.list "$stage/usr/lib/opkg/info/"
printf 'dest root /\narch all 1\narch noarch 1\narch @ARCH@ 10\n' >"$tmp/opkg.conf"
opkg --offline-root "$stage" -f "$tmp/opkg.conf" install "$tmp/@KMOD@" "$tmp/@USER@"
(cd "$stage/usr/libexec/tswg" && sha256sum -c - <<'PAYLOAD'
@PAYLOAD@
PAYLOAD
)
disabled
if test ! -e /etc/tswg; then
    mkdir /etc/tswg
    touch /etc/tswg/@MARKER@
fi
touch "$stage/usr/libexec/tswg/.installed"
publishing=1
mv "$stage/usr/libexec/tswg" "$base"
ln -s "$base/tswg" /usr/sbin/tswg
ln -s "$base/init" /etc/init.d/tswg
publishing=
cat <<'HELP'
Installed inactive.
@USAGE@
HELP
exit 0
