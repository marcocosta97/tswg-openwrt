#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
@CHECK@
@VERSIONS@
@PROVIDER@
@ACTIVE@
@RECOVERY@
@HEALTH@
@SUMMARY@
action=${1-check}
case "$action" in
    -h|--help|help)
        echo "Usage: sh $0 recover | check | install [--yes] | update [--yes]"
        echo "Example: sh $0 check  (router checks and internal package digests only)"
        echo "Example: sh $0 install  (install inactive, --yes skips only confirmation)"
        exit 0 ;;
    recover)
        test "$#" = 1 || exit 2
        exec 9>/var/run/tswg-admin.lock
        flock -w 3 9 || fail 'Transition in progress'
        recover_package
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
    test -r /proc/self/mountinfo || fail 'Cannot inspect mounts'
    if test "$action" = update && mounted; then
        active_ready
    else
        disabled
        if mounted; then fail 'Restore the original tailscaled mount first'; fi
        test -z "$active" || fail 'Provider changed during update'
    fi
    test "$(cat /proc/sys/kernel/tainted)" = 0 || fail 'Kernel tainted. Reboot into stock firmware first.'
    test ! -e "$previous" && test ! -L "$previous" || fail 'Resolve the pending update first'
    absent "$removing" || fail 'Complete the interrupted removal with sh install.sh recover'
    space=@FLASH_KIB@
    set -- "$base" /usr/sbin/tswg /etc/init.d/tswg "$boot" /sys/module/tswg
    if test "$action" = update; then
        if test -n "$active"; then installed_tree; else update_ready; fi
        test -f /etc/tswg/@MARKER@ || fail 'Missing saved profile marker'
        test ! -e "$base/.rollback" && test ! -L "$base/.rollback" || fail 'Resolve the pending update first'
        upgrade_version
        test "$order" = upgrade || fail 'Already up to date'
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
    if test -z "$active"; then check_ram; fi
    test -s /usr/lib/opkg/status || fail 'Missing opkg database'
    command -v opkg >/dev/null || fail 'Restore the opkg database and tools'
}
printf '\nChecking router and packages...\n'
preflight
first_mode=$active
first_version=${installed:-}
bundle=$0
case "$0" in
    /tmp/tswg-download.??????/installer) bundle=${0%/*}/package.run ;;
esac
offset=@OFFSET@
tmp=$(mktemp -d /tmp/tswg-package.XXXXXX)
stage=
publishing=
# A disconnected terminal must not interrupt the transition or rollback.
progress() {
    if test -n "$active"; then
        (echo "$1" >&8) || :
    else
        echo "$1"
    fi
}
# shellcheck disable=SC2329 # EXIT trap
cleanup() {
    if test -n "$recover"; then
        trap '' INT HUP TERM
        set +e
        progress 'Restoring the previous version and restarting Tailscale...'
        (set -e; restore_service)
        result=$?
        if test "$result" = 0; then
            progress 'Update failed. Previous service restarted. Check tswg status.'
        else
            if ours && test "$(uci -q get tailscale.settings.enabled)" = 0; then
                uci revert tailscale.settings.enabled
            fi
            progress 'Automatic recovery failed. Inspect tswg status before continuing.'
        fi
    fi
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
confirm() {
    if test "${1:-}" = --yes; then return; fi
    if ! ( : </dev/tty ) 2>/dev/null; then
        fail "No controlling terminal. Use ssh -t with a local file, or explicitly pass $action --yes."
    fi
    printf '\nContinue? [y/N] '
    IFS= read -r reply </dev/tty || fail 'Cancelled'
    case "$reply" in y|Y|yes|Yes|YES) ;; *) fail 'Cancelled' ;; esac
}
if test -n "$active"; then
    summary
    printf '\nUpgrade %s to %s. The tunnel will stop. LAN traffic may be blocked or use the WAN.\n' "$installed" "$new"
    confirm "${2:-}"
    exec 9>/var/run/tswg-admin.lock
    flock -w 3 9 || fail 'Transition in progress'
    preflight
    test "$first_version" = "$installed" || fail 'Installed version changed'
    echo 'Checking the current tunnel and rollback files. This can take a few minutes.'
    begin_update
    check_ram
fi
tail -c "+$offset" "$bundle" | head -c @KMOD_SIZE@ >"$tmp/@KMOD@"
tail -c "+$((offset + @KMOD_SIZE@))" "$bundle" | head -c @USER_SIZE@ >"$tmp/@USER@"
tail -c "+$((offset + @KMOD_SIZE@ + @USER_SIZE@))" "$bundle" >"$tmp/@AGENT_PKG@"
(cd "$tmp" && sha256sum -c - >/dev/null <<'PINS'
@ARCHIVES@
PINS
)
if test "$bundle" != "$0"; then rm "$bundle"; fi
check_ram
if test -z "$active"; then
    summary
    printf '\nChecks passed. Available RAM: %s KiB.\n' "$available"
    test "$action" != check || exit 0
    if test "$action" = update; then
        printf '\nUpgrade %s to %s. Keep the previous package until tswg confirm.\n' "$installed" "$new"
    fi
    confirm "${2:-}"
    exec 9>/var/run/tswg-admin.lock
    flock -w 3 9 || fail 'Transition in progress'
    preflight
    test "$first_mode" = "$active" && test "$first_version" = "${installed:-}" || fail 'Installation changed'
fi
progress '[1/3] Installing packages into staging...'
stage=$(mktemp -d /usr/libexec/.tswg.XXXXXX)
mkdir -p "$stage/usr/libexec/tswg" "$stage/var/lock" "$stage/var/opkg-lists" "$stage/usr/lib/opkg/info" "$stage/etc/opkg" "$stage/tmp"
cp /usr/lib/opkg/status "$stage/usr/lib/opkg/status"
cp /usr/lib/opkg/info/*.list "$stage/usr/lib/opkg/info/"
printf 'dest root /\narch all 1\narch noarch 1\narch @ARCH@ 10\n' >"$tmp/opkg.conf"
opkg --offline-root "$stage" -f "$tmp/opkg.conf" install "$tmp/@KMOD@" "$tmp/@USER@" "$tmp/@AGENT_PKG@"
progress '[2/3] Verifying installed files...'
(cd "$stage/usr/libexec/tswg" && sha256sum -c - >/dev/null <<'PAYLOAD'
@PAYLOAD@
PAYLOAD
)
disabled
progress '[3/3] Switching to the verified package...'
if test ! -e /etc/tswg; then
    mkdir /etc/tswg
    touch /etc/tswg/@MARKER@
fi
touch "$stage/usr/libexec/tswg/.installed"
if test "$action" = update; then
    if test -n "$active"; then
        installed_tree
        detach
    else
        update_ready
    fi
    df -k /usr/libexec | awk 'END {exit !($4>8192)}' || fail 'Insufficient flash reserve after staging'
    candidate="$stage/usr/libexec/tswg"
    package_digest "$base" >"$candidate/.rollback"
    if test -n "$active"; then test "$(cat "$tmp/old")" = "$(cat "$candidate/.rollback")" || fail 'Original files changed'; fi
    if test -f "$base/.original"; then cp "$base/.original" "$candidate/.original"; fi
    cat >"$candidate/.installed" <<'CANDIDATE'
@PAYLOAD@
CANDIDATE
    mv "$candidate" "$previous"
    sync
    if ! "$previous/agent" --tswg-exchange; then
        # A signal after the exchange must never discard the previous installation.
        if test -f "$previous/.rollback" && test ! -e "$base/.rollback"; then mv "$previous" "$candidate"; fi
        fail 'Atomic update failed. Check tswg status before continuing.'
    fi
    sync
    if test -n "$active"; then
        progress 'Restarting Tailscale and checking the tunnel...'
        (attach boot)
        wait_service updated
        recover=
        progress 'Tunnel restored. Check connectivity from the LAN before running tswg confirm.'
        exit 0
    fi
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
