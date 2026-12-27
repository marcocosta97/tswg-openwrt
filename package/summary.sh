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

Router  (@NAME@)
  Device: $board
  Firmware: $firmware $channel build $build
  Kernel: $kernel ($arch)

Current installation
  Tailscale: $current
  Original: $origin
  Admon: $admon
  gl-tailscale-fix: $fix
  Auto-updater: $updater
  Kill switch: $(setting kill_switch)
  Follow exit node: $(setting ks_follow_exit_node)

Before you continue
  - Use the LAN and keep physical access. Keep Tailscale off in GL.iNet.
  - GL.iNet manages one service. Enabling tswg mounts it over the original
    binary. The original stays on flash. Back it up separately.
  - The login in /etc/tailscale/ is preserved. A new login in /etc/tswg/
    creates a separate node. Its IP, approval, tags and permissions may differ.
  - Pause automatic updates. Disable tswg before updating Tailscale,
    Admon, gl-tailscale-fix or the firmware.

Experimental client only. Use at your own risk.
  - No built-in kill switch. Existing switches may block Internet access.
  - Kernel ACL coverage is partial. Only a subset of inbound TCP/UDP rules
    is enforced. Flushing the firewall can remove those rules.
SUMMARY
}
