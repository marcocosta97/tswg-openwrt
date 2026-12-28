#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
umask 077
@CHECK@
check_files() {
    cd "$base"
    sha256sum -c - <<'FILES' >/dev/null
@FILES@
FILES
}
@PROVIDER@
absent() { test ! -e "$1" && test ! -L "$1"; }
firewall_status() {
    if ! verify_table 2>/dev/null; then
        echo firewall=unknown
        echo grants=unknown
        return
    elif test ! -e /sys/class/net/tailscale0; then
        echo firewall=stale
        echo grants=inactive
        return
    fi
    echo firewall=verified
    if printf '%s\n' "$table" | grep -q 'elements = .*"tailscale0"'; then
        case "$kind" in
            live|control) echo "grants=$kind" ;;
            *) echo grants=unknown ;;
        esac
    else
        echo grants=closed
    fi
}
verify_previous() {
    package_tree "$previous"
    test -s "$base/.rollback" && test ! -L "$base/.rollback" || fail 'No pending update'
    expected=$(cat "$base/.rollback")
    actual=$(package_digest "$previous")
    test "$expected" = "$actual" || fail 'Rollback package changed. Inspect before continuing.'
}
discard_previous() {
    rm "$previous"/.installed "$previous"/NOTICE "$previous"/agent "$previous"/init \
        "$previous"/tswg "$previous"/tswg.ko "$previous"/tswgd
    rm -f "$previous"/.original "$previous"/.rollback
    rmdir "$previous"
}
usage() {
    echo 'Usage: tswg status|enable|disable|update|rollback|confirm|uninstall'
    cat <<'HELP'
@USAGE@
HELP
}
case "${1:-}" in
    -h|--help|help|'') usage; exit 0 ;;
esac
test "$#" = 1 || fail 'Expected a single command'
# The downloaded installer takes the admin lock and repeats preflight.
if test "$1" = update; then
    check_board
    installed_tree
    if ! absent "$previous" || ! absent "$base/.rollback"; then fail 'Run tswg confirm or rollback first'; fi
    tmp=$(mktemp -d /tmp/tswg-update.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 \
        -o "$tmp/install.sh" https://tswg.mcosta.it/install.sh
    sh "$tmp/install.sh" update
    exit 0
fi
exec 9>/var/run/tswg-admin.lock
flock -w 3 9 || fail 'Transition in progress'
case "$1" in
    status)
        echo package=@TAG@
        echo profile=@NAME@
        if ours; then echo 'provider=alpha'; elif mounted; then echo 'provider=unknown'; else echo 'provider=original'; fi
        if test -L "$boot"; then
            echo boot=on
            if ! ours; then echo warning=boot_provider_mismatch; fi
        else echo boot=off; fi
        if test -s "$base/.rollback" && test -d "$previous"; then
            echo rollback=pending
        elif ! absent "$previous" || ! absent "$base/.rollback"; then
            echo rollback=incomplete
        fi
        if test -f "$lan_file"; then
            if ip -4 rule show pref 5100 | grep -q 'iif lo'; then echo lan=protected; else echo lan=missing; fi
        fi
        if ip -d link show tailscale0 2>/dev/null | grep -qw tswg; then
            echo path=kernel
            if ours; then
                timeout 4 "$base/agent" --tswg-status || echo policy=unknown
            fi
        elif test -e /sys/class/net/tailscale0; then echo path=other; else echo path=stopped; fi
        if test -e /sys/class/net/tailscale0 || test -f "$fw_state" || table_present; then
            firewall_status
        else
            echo firewall=inactive
            echo grants=inactive
        fi ;;
    attach) attach boot ;;
    detach) detach ;;
    enable)
        disabled
        if ! absent "$boot"; then test "$(readlink "$boot")" = ../init.d/tswg; fi
        attach enable
        if absent "$boot"; then ln -s ../init.d/tswg "$boot" || { detach; exit 1; }; fi ;;
    confirm)
        verify_previous
        ours && test -L "$boot" || fail 'Enable the update and check connectivity first'
        (check_files)
        discard_previous
        rm "$base/.rollback"
        echo 'Previous package removed' ;;
    rollback)
        check_board
        update_ready
        verify_previous
        "$base/agent" --tswg-exchange || fail 'Cannot exchange packages'
        sync
        discard_previous
        echo 'Previous package restored. Run tswg enable with Tailscale off.' ;;
    disable|uninstall)
        if test "$1" = uninstall; then
            if ! absent "$previous" || ! absent "$base/.rollback"; then
                fail 'Resolve the pending update first'
            fi
        fi
        disabled
        if ! absent "$boot"; then
            test "$(readlink "$boot")" = ../init.d/tswg
        fi
        detach
        if test -L "$boot"; then rm "$boot"; fi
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
