# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

active=
recover=
active_ready() {
    ours && test "$(readlink "$boot")" = ../init.d/tswg && test -d /sys/module/tswg ||
        fail 'Unexpected active provider'
    test "$(uci -q get tailscale.settings.enabled)" = 1 ||
        fail 'Run tswg disable to upgrade a paused installation'
    test -s /etc/tswg/tailscaled.state || fail 'Sign in first or use a disabled installation'
    command -v jsonfilter >/dev/null || fail 'Missing jsonfilter'
    changes=$(uci changes tailscale)
    test -z "$changes" || fail 'Finish pending GL.iNet changes first'
    active=1
}

stop_service() {
    uci set tailscale.settings.enabled=0
    timeout 35 /etc/init.d/tailscale stop 8>&- 9>&- || :
    for _ in $(seq 1 35); do
        if (idle) 2>/dev/null; then return 0; fi
        sleep 1
    done
    fail 'GL.iNet did not stop Tailscale'
}
start_service() {
    ours || fail 'Refusing to start another provider'
    uci revert tailscale.settings.enabled
    test "$(uci -q get tailscale.settings.enabled)" = 1 || fail 'Tailscale setting changed'
    timeout 35 /etc/init.d/tailscale start 8>&- 9>&-
}
begin_update() {
    ids=$(identity)
    verify_table || fail 'Check the current firewall before updating'
    ip -d link show tailscale0 | grep -qw tswg || fail 'Check the current tunnel before updating'
    package_digest "$base" >"$tmp/old"
    active_ready
    test "$(identity)" = "$ids" || fail 'Tailscale identity changed'
    # Keep the boot link intact. UCI overrides are temporary until reverted.
    echo 'Updating tswg. Leave the router powered on until the tunnel restarts.'
    trap '' HUP PIPE
    exec 8>&1 >"$tmp/transition.log" 2>&1
    recover=1
    progress 'Stopping Tailscale and verifying the update...'
    stop_service
    disabled
}
check_files() {
    if test -f "$base/.rollback"; then
        (cd "$base" && sha256sum -c - >/dev/null <<'NEW'
@PAYLOAD@
NEW
        )
    else
        (cd "$base" && sha256sum -c "$tmp/old" >/dev/null)
    fi
}
wait_service() {
    start_service
    for _ in $(seq 1 30); do
        if healthy "$1"; then return 0; fi
        sleep 3
    done
    fail 'The tunnel did not recover'
}
# shellcheck disable=SC2329 # Called from the exit trap.
restore_service() {
    if test "$(uci -q get tailscale.settings.enabled)" = 1; then stop_service; fi
    disabled
    if test -s "$base/.rollback"; then
        (cd "$previous" && sha256sum -c "$tmp/old" >/dev/null)
        detach
        "$base/agent" --tswg-exchange
        sync
    fi
    if test -n "$stage" && test -f "$previous/.rollback" && test ! -e "$base/.rollback"; then
        mv "$previous" "$stage/rejected"
    fi
    if ! mounted; then
        # An interrupted detach can leave an owned module after unmount.
        release
        (attach boot)
    fi
    wait_service restored
}
