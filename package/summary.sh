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
    instruction='Keep Tailscale off in GL.iNet.'
    if test -n "$active"; then instruction='Leave the GL.iNet panel unchanged.'; fi
    case "$(uci -q get tailscale.settings.killswitch || :)" in
        0) native=Off ;;
        1) native='Enabled with an exit node' ;;
        *) native='Default (enabled with an exit node)' ;;
    esac
    if ip -4 rule show pref 5280 | grep -q 'iif br-lan blackhole'; then
        native="$native (LAN block active)"
    fi
    # Branding alone is not proof of who installed the binary.
    case "$current" in *.by.admon.*) admon='Branded build' ;; esac
    if test -f /rom/usr/sbin/tailscaled && test ! -L /rom/usr/sbin/tailscaled; then
        rom=$(sha256sum /rom/usr/sbin/tailscaled)
        current_hash=$(sha256sum "$daemon")
        if test "${rom%% *}" = "${current_hash%% *}"; then origin='Stock (matches ROM)'; fi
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
  GL.iNet kill switch: $native
  gl-tailscale-fix / Kill switch: $(setting kill_switch)
  gl-tailscale-fix / Follow exit node: $(setting ks_follow_exit_node)

Before you continue
  - Use the LAN and keep physical access. $instruction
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
