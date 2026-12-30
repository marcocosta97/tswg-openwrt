# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

# Never print identifiers. An exit is optional, but must stay the same if set.
identity() {
    # jsonfilter returns 1 when the optional exit field is absent.
    timeout 6 /usr/sbin/tailscale status --json |
        jsonfilter -e '@.BackendState' -e '@.Self.ID' -e '@.ExitNodeStatus.ID' |
        awk 'NR == 1 {running=($0=="Running"); next}
             NF == 1 {print; ids++}
             END {exit !(running && ids==NR-1 && (ids==1 || ids==2))}'
}
healthy() {
    ours && ip -d link show tailscale0 | grep -qw tswg && verify_table || return 1
    case "$kind" in live|control) ;; *) return 1 ;; esac
    now=$(identity) && test "$now" = "$ids" || return 1
    count=$(printf '%s\n' "$ids" | awk 'END {print NR}')
    if test "$count" = 2; then
        ip -4 route show table 52 | grep -Eq '^default dev tailscale0( |$)' || return 1
    fi
    # Alpha 4 has no agent diagnostics. Still check its exit route on restoration.
    if test "$1" = restored && test "${installed:-}" = v0.1.0-alpha.4; then return 0; fi
    state=$(timeout 4 "$base/agent" --tswg-status) || return 1
    if test "$count" = 1; then
        echo "$state" | grep -qx policy=no_exit_selected
        return
    fi
    if echo "$state" | grep -qx policy=verified; then
        echo "$table" | grep -q 'elements = .*"tailscale0"' || return 1
    else
        echo "$state" | grep -qx policy=shields_up || return 1
    fi
    echo "$state" | grep -qx exit_node=online || return 1
    # Require recent evidence only during transitions, never disconnect an idle tunnel.
    echo "$state" | awk -F= '$1=="last_handshake" && $2~/^[0-9]+s$/ && $2+0<=180 {ok=1} END {exit !ok}'
}
