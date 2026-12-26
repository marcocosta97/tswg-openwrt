#!/bin/sh /etc/rc.common
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Load the add-on before S80tailscale. GL remains the only service owner.
START=@START@

start() {
    /usr/sbin/tswg attach
}

stop() {
    /usr/sbin/tswg detach
}
