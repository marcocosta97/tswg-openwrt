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
        echo "Usage: sh $0 check | install [--yes] | update [--yes]"
        echo "Example: sh $0 check  (router checks and internal package digests only)"
        echo "Example: sh $0 install  (install inactive, --yes skips only confirmation)"
        exit 0 ;;
    check) test "$#" -le 1 || exit 2 ;;
    install|update) test "$#" = 1 || { test "$#" = 2 && test "$2" = --yes; } || exit 2 ;;
    *) exit 2 ;;
esac
check_ram() {
    available=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    case "$available" in ''|*[!0-9]*) fail 'Cannot determine available RAM' ;; esac
    test "$available" -gt @RAM_KIB@ ||
        fail "Available RAM: $available KiB. Need more than @RAM_KIB@ KiB. Free memory and retry."
}
preflight() {
    check_board
    disabled
    test -r /proc/self/mountinfo || fail 'Cannot inspect mounts'
    if mounted; then fail 'Restore the original tailscaled mount first'; fi
    test "$(cat /proc/sys/kernel/tainted)" = 0 || fail 'Kernel tainted. Reboot into stock firmware first.'
    test ! -e "$previous" && test ! -L "$previous" || fail 'Resolve the pending update first'
    space=@FLASH_KIB@
    set -- "$base" /usr/sbin/tswg /etc/init.d/tswg "$boot" /sys/module/tswg
    if test "$action" = update; then
        update_ready
        test -f /etc/tswg/@MARKER@ || fail 'Missing saved profile marker'
        test ! -e "$base/.rollback" && test ! -L "$base/.rollback" || fail 'Resolve the pending update first'
        installed=$(sed -n 's/^[[:space:]]*echo package=//p' "$base/tswg")
        old=$(echo "$installed" | sed -n 's/^v0[.]1[.]0-alpha[.]\([0-9][0-9]*\)$/\1/p')
        new=@TAG@
        test -n "$old" && test "$old" -ge 4 && test "$old" -lt "${new##*.}" ||
            fail "Expected a newer compatible release (installed: $installed, offered: $new)"
        space=@UPDATE_KIB@
        set --
    fi
    for path in "$@" /lib/modules/@KERNEL@/tswg.ko; do
        if test -e "$path" || test -L "$path"; then fail "Conflict at $path. Disable and uninstall the previous add-on first."; fi
    done
    test ! -L /etc/tswg || fail 'Unexpected identity symlink'
    if test -e /etc/tswg; then
        test -f /etc/tswg/@MARKER@ && test ! -L /etc/tswg/@MARKER@ || fail 'Unrecognized /etc/tswg. Preserve it and inspect before retrying.'
    fi
    df -k /usr/libexec | awk -v min="$space" 'END {exit !($4>min)}' || fail "Need over $space KiB free flash"
    check_ram
    test -s /usr/lib/opkg/status || fail 'Missing opkg database'
    command -v opkg >/dev/null || fail 'Restore the opkg database and tools'
}
printf '\nChecking router and packages...\n'
preflight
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
tail -c "+$((offset + @KMOD_SIZE@))" "$0" | head -c @USER_SIZE@ >"$tmp/@USER@"
tail -c "+$((offset + @KMOD_SIZE@ + @USER_SIZE@))" "$0" >"$tmp/@AGENT_PKG@"
(cd "$tmp" && sha256sum -c - >/dev/null <<'PINS'
@ARCHIVES@
PINS
)
# Only the bootstrap's private copy is disposable. Keep standalone .run files.
case "$0" in
    /tmp/tswg-download.??????/package.run)
        if test "${temporary_bundle:-}" = 1; then rm "$0"; fi ;;
esac
check_ram
summary
printf '\nChecks passed. Available RAM: %s KiB.\n' "$available"
test "$action" != check || exit 0
if test "$action" = update; then
    printf '\nUpgrade %s to %s. Keep the previous package until tswg confirm.\n' "$installed" "$new"
fi
if test "${2:-}" != --yes; then
    if ! ( : </dev/tty ) 2>/dev/null; then
        fail "No controlling terminal. Use ssh -t with a local file, or explicitly pass $action --yes."
    fi
    printf '\nContinue? [y/N] '
    IFS= read -r reply </dev/tty || fail 'Cancelled'
    case "$reply" in y|Y|yes|Yes|YES) ;; *) fail 'Cancelled' ;; esac
fi
exec 9>/var/run/tswg-admin.lock
flock -w 3 9 || fail 'Transition in progress'
preflight
printf '\n[1/3] Installing packages into staging...\n'
stage=$(mktemp -d /usr/libexec/.tswg.XXXXXX)
mkdir -p "$stage/usr/libexec/tswg" "$stage/var/lock" "$stage/var/opkg-lists" "$stage/usr/lib/opkg/info" "$stage/etc/opkg" "$stage/tmp"
cp /usr/lib/opkg/status "$stage/usr/lib/opkg/status"
cp /usr/lib/opkg/info/*.list "$stage/usr/lib/opkg/info/"
printf 'dest root /\narch all 1\narch noarch 1\narch @ARCH@ 10\n' >"$tmp/opkg.conf"
opkg --offline-root "$stage" -f "$tmp/opkg.conf" install "$tmp/@KMOD@" "$tmp/@USER@" "$tmp/@AGENT_PKG@"
echo '[2/3] Verifying installed files...'
(cd "$stage/usr/libexec/tswg" && sha256sum -c - >/dev/null <<'PAYLOAD'
@PAYLOAD@
PAYLOAD
)
disabled
echo '[3/3] Installing tswg commands...'
if test ! -e /etc/tswg; then
    mkdir /etc/tswg
    touch /etc/tswg/@MARKER@
fi
touch "$stage/usr/libexec/tswg/.installed"
if test "$action" = update; then
    update_ready
    df -k /usr/libexec | awk 'END {exit !($4>8192)}' || fail 'Insufficient flash reserve after staging'
    candidate="$stage/usr/libexec/tswg"
    package_digest "$base" >"$candidate/.rollback"
    mv "$candidate" "$previous"
    sync
    if ! "$previous/agent" --tswg-exchange; then
        # A signal after the exchange must never discard the previous installation.
        if test -f "$previous/.rollback" && test ! -e "$base/.rollback"; then mv "$previous" "$candidate"; fi
        fail 'Atomic update failed. Check tswg status before continuing.'
    fi
    sync
    echo 'After checking connectivity, run tswg confirm. To revert, turn Tailscale off, run tswg disable, then tswg rollback.'
else
    publishing=1
    mv "$stage/usr/libexec/tswg" "$base"
    ln -s "$base/tswg" /usr/sbin/tswg
    ln -s "$base/init" /etc/init.d/tswg
    publishing=
fi
cat <<'HELP'

Installed inactive. Keep Tailscale off in GL.iNet.

Next steps
  1. Run: tswg enable
  2. Run: tswg status   (expect provider=alpha, boot=on, path=stopped)
  3. Turn on Tailscale in GL.iNet and sign in if prompted.
  4. Run: tswg status   (expect path=kernel)

Run tswg --help for rollback and removal instructions.
HELP
exit 0
