#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Feed alpha-supervisor_linux.go on stdin. nft --check never commits rules.
set -eu
barrier=$(sed -n '/^const barrier = /,/^`$/p' | sed '1s/^const barrier = `//; $d; s/tswg_alpha/tswg_startup_test/g')
test -n "$barrier"
# A second startup must also succeed when the first left live grants behind.
nft --check -f - <<RULES
$barrier
add rule inet tswg_startup_test grants counter accept
add element inet tswg_startup_test live { "tailscale0" }
$barrier
RULES
