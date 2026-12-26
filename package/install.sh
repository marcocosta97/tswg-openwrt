#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
@CHECK@
case "${1:-check}" in
    -h|--help|help) echo "Usage: sh $0 check|install"; echo "Example: sh $0 install"; exit 0 ;;
    check|install) test "$#" -le 1 ;;
    *) exit 2 ;;
esac
exec 9>/var/run/tswg-admin.lock
flock -w 3 9
check_board
idle
test "$(uci -q get tailscale.settings.enabled)" = 0
test "$(cat /proc/sys/kernel/tainted)" = 0
base=/usr/libexec/tswg
for path in "$base" /usr/sbin/tswg /etc/init.d/tswg /etc/rc.d/S79tswg /sys/module/tswg /lib/modules/@KERNEL@/tswg.ko; do
    if test -e "$path" || test -L "$path"; then echo "Conflict at $path" >&2; exit 1; fi
done
test ! -L /etc/tswg
if test -e /etc/tswg; then test -f /etc/tswg/.alpha-1087; fi
df -k /usr/libexec | awk 'END {exit !($4>52000)}'
awk '/^MemAvailable:/ {ok=$2>34000} END {exit !ok}' /proc/meminfo
test -s /usr/lib/opkg/status
offset=@OFFSET@
tmp=$(mktemp -d /tmp/tswg-package.XXXXXX)
stage=
publishing=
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
echo 'Mango 2 build 1087 alpha preflight passed'
test "${1:-check}" = install || exit 0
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
idle
mkdir -p /etc/tswg
touch /etc/tswg/.alpha-1087 "$stage/usr/libexec/tswg/.installed"
publishing=1
mv "$stage/usr/libexec/tswg" "$base"
ln -s "$base/tswg" /usr/sbin/tswg
ln -s "$base/init" /etc/init.d/tswg
publishing=
echo 'Installed inactive. Run tswg enable while GL Tailscale is off.'
exit 0
