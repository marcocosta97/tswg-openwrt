#!/bin/sh /etc/rc.common
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Load the add-on before S80tailscale. GL remains the only service owner.
START=@START@

start() {
    if /usr/sbin/tswg attach; then return 0; fi
    # S80 reads UCI even when S79 failed. Keep the saved preference for the next boot.
    if [ "$(uci -q get tailscale.settings.enabled)" = 1 ]; then
        if uci set tailscale.settings.enabled=0 && [ "$(uci -q get tailscale.settings.enabled)" = 0 ]; then
            logger -t tswg 'Attach failed. Tailscale paused for this boot. Check tswg status.'
        else
            logger -t tswg 'Attach failed. Cannot pause GL Tailscale. Check the active provider.'
        fi
    fi
    return 1
}

stop() {
    /usr/sbin/tswg detach
}
