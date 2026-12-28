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
# Only locally generated IPv4 replies to the LAN may precede Tailscale table 52.
# Never give forwarded traffic or a WAN default route this exception.
lan_file=/var/run/tswg.lan
lan_rule() {
    ip -4 rule "$1" pref 5100 iif lo from "$2" to "$3" lookup main suppress_prefixlength 0
}
protect_lan() {
    address=$(uci -q get network.lan.ipaddr)
    mask=$(uci -q get network.lan.netmask)
    prefix=$(ipcalc.sh "$address" "$mask" | awk -F= '
        /^NETWORK=/ {net=$2} /^PREFIX=/ {bits=$2}
        END {if (net && bits>0 && bits<=32) print net "/" bits}')
    test -n "$prefix" || fail 'Cannot identify the LAN subnet'
    existing=$(ip -4 rule show pref 5100)
    test -z "$existing" || fail 'Routing priority 5100 is in use'
    printf '%s %s\n' "$address" "$prefix" >"$lan_file.tmp"
    lan_rule add "$address" "$prefix" || { rm -f "$lan_file.tmp"; return 1; }
    mv "$lan_file.tmp" "$lan_file"
}
release() {
    if test -f "$lan_file"; then
        read -r address prefix <"$lan_file"
        if test -n "$(ip -4 rule show pref 5100)"; then
            lan_rule del "$address" "$prefix" || return 1
        fi
        rm "$lan_file"
    fi
    for module in tswg @RELEASE_MODULES@; do
        if test -f "/var/run/tswg.$module"; then
            if test -d "/sys/module/$module"; then rmmod "$module" || return 1; fi
            rm -f "/var/run/tswg.$module"
        fi
    done
}
# Match the supervisor's stateless snapshot, excluding the expiring element.
fw_state=/var/run/tswg.firewall
verify_table() {
    test -f "$fw_state" && read -r expected kind < "$fw_state" || return 1
    table=$(nft -s -n list table inet tswg_alpha) || return 1
    digest=$(printf '%s\n' "$table" | sed '/^[[:space:]]*elements = /d' | sha256sum) || return 1
    test "${digest%% *}" = "$expected"
}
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
table_present() {
    tables=$(nft list tables) || fail 'Cannot inspect firewall tables'
    printf '%s\n' "$tables" | grep -qx 'table inet tswg_alpha'
}
clear_firewall() {
    if table_present; then
        verify_table || fail 'Unrecognized tswg firewall state. Inspect before switching providers.'
        nft delete table inet tswg_alpha || fail 'Cannot remove tswg firewall table'
        if table_present; then fail 'tswg firewall table still present'; fi
    fi
    rm -f "$fw_state" "$fw_state.new"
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
    if table_present; then fail 'Stale firewall table'; fi
    # Preserve the pre-enable baseline across boots and avoid hashing flash twice.
    if test "$1" = enable || test ! -s "$base/.original"; then record_original; fi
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
    protect_lan
    mount -o bind "$base/agent" "$daemon"
    ours
    trap - EXIT
}
detach() {
    idle
    if mounted; then ours || fail 'Refusing to detach a foreign mount'; fi
    clear_firewall
    if mounted; then umount "$daemon"; fi
    verify_original
    release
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
    update_ready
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
