# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
ours() { mounted && test "$base/agent" -ef "$daemon"; }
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
            warning='Warning: original tailscaled changed since activation. Check the update before restarting. File left untouched.'
            if test -n "${recover:-}"; then progress "$warning"; else echo "$warning" >&2; fi
        else
            echo 'Original tailscaled SHA-256 verified'
        fi
    fi
}
# Only locally generated IPv4 replies to the LAN may precede Tailscale table 52.
# Never give forwarded traffic or a WAN default route this exception.
lan_file=/var/run/tswg.lan
lan_rule() {
    ip -4 rule "$1" pref 5100 iif lo from "$2" to "$3" lookup main suppress_prefixlength 0
}
lan_config() {
    address=$(uci -q get network.lan.ipaddr) || return 1
    mask=$(uci -q get network.lan.netmask) || return 1
    prefix=$(ipcalc.sh "$address" "$mask" | awk -F= '
        /^NETWORK=/ {net=$2} /^PREFIX=/ {bits=$2}
        END {if (net && bits>0 && bits<=32) print net "/" bits}')
    test -n "$prefix"
}
lan_status() {
    read -r saved_address saved_prefix <"$lan_file" || return 1
    rules=$(ip -4 rule show pref 5100) || return 1
    if test -z "$rules"; then
        echo missing
    elif printf '%s\n' "$rules" | awk -v src="$saved_address" -v dst="$saved_prefix" '
        {$1=$1}
        $0=="5100: from " src " to " dst " iif lo lookup main suppress_prefixlength 0" {found=1}
        END {exit !found}'; then
        lan_config || return 1
        if test "$address $prefix" = "$saved_address $saved_prefix"; then echo protected; else echo stale; fi
    else
        echo foreign
    fi
}
protect_lan() {
    lan_config || fail 'Cannot identify the LAN subnet'
    existing=$(ip -4 rule show pref 5100)
    test -z "$existing" || fail 'Routing priority 5100 is in use'
    printf '%s %s\n' "$address" "$prefix" >"$lan_file.tmp"
    lan_rule add "$address" "$prefix" || { rm -f "$lan_file.tmp"; return 1; }
    mv "$lan_file.tmp" "$lan_file"
}
release() {
    if test -f "$lan_file"; then
        state=$(lan_status) || fail 'Cannot verify LAN rule'
        case "$state" in
            protected|stale)
                read -r address prefix <"$lan_file"
                lan_rule del "$address" "$prefix" || return 1 ;;
            foreign) echo 'Unrelated rule at priority 5100 left untouched' >&2 ;;
        esac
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
    if test ! -s "$base/.original"; then
        record_original
    elif test "$1" = enable; then
        if absent "$base/.rollback"; then record_original; else verify_original; fi
    fi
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
    if test "${1:-}" = disable && test -L "$boot"; then rm "$boot"; fi
    verify_original
    release
}
