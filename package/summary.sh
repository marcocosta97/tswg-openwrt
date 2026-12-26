# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
setting() {
    case "$(uci -q get "ts-fix.settings.$1" || :)" in
        1) echo On ;; 0) echo Off ;; *) echo Unknown ;;
    esac
}
summary() {
    origin=Unknown admon=Unknown fix=Unknown updater=Unknown
    current=$(version)
    # Branding alone is not proof of who installed the binary.
    case "$current" in *.by.admon.*) admon='Branded build' ;; esac
    if test -f /rom/usr/sbin/tailscaled && test ! -L /rom/usr/sbin/tailscaled; then
        rom=$(sha256sum /rom/usr/sbin/tailscaled)
        active=$(sha256sum "$daemon")
        if test "${rom%% *}" = "${active%% *}"; then origin='Stock (matches ROM)'; fi
    fi
    if test -x /etc/init.d/ts-fix && test -f /etc/config/ts-fix; then fix=Present; fi
    if sed 's/#.*//' /etc/crontabs/root 2>/dev/null |
        grep -Eiq '(tailscale[[:space:]]+update|update[-_]tailscale|tailscale[-_]update|ts-fix[[:space:]]+update)'; then
        updater='Possible scheduled update'
    fi
    cat <<SUMMARY
Device: $board / $firmware $channel build $build. Target: @NAME@
Kernel: $kernel / $abi / $arch
Tailscale: $current. Original: $origin. Admon: $admon
gl-tailscale-fix: $fix. Auto-updater: $updater
Kill switch: $(setting kill_switch). Follow exit node: $(setting ks_follow_exit_node)
Use a local LAN with physical access. Turn Tailscale off in GL.iNet before installing or switching.
GL.iNet keeps one service. A bind mount covers the original binary while enabled.
The original stays on flash. This is not a backup. Consider an external copy.
Existing /etc/tailscale/ login stays separate. A new /etc/tswg/ login creates
a separate node. Its IP, approval, tags and permissions may differ.
Disable tswg before Tailscale, Admon, gl-tailscale-fix or firmware updates.
Pause conflicting auto-updaters yourself before enabling tswg.
Existing kill switches may block Internet during stops or switches.
Experimental client only. No built-in kill switch. Kernel ACL coverage is partial:
only a subset of inbound TCP/UDP rules. A firewall flush can remove them.
SUMMARY
}
