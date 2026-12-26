#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Run via sh -s on a Mango with the alpha enabled and Tailscale running.
set -eu
# CLI requests from the panel briefly use both executables.
parent=$(pgrep -f '^/usr/sbin/tailscaled ')
child=$(pgrep -f '^/usr/libexec/tswg/tswgd ')
test /proc/"$parent"/exe -ef /usr/libexec/tswg/agent
test /proc/"$child"/exe -ef /usr/libexec/tswg/tswgd
test "$(awk '/^PPid:/ {print $2}' "/proc/$child/status")" = "$parent"
# gl_tailscale passes the entire result to a single-argument shell test.
test "$(pgrep -f tailscaled)" = "$parent"
echo 'GL.iNet sees one supervisor and its child runs the bundled daemon'
