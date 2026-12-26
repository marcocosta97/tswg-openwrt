# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Other boot services can hold opkg's lock while S79tswg runs.
check_kernel() {
    grep -Fxq 'Package: kernel' "$1" &&
    grep -Fxq 'Version: @ABI@' "$1" &&
    grep -Fxq 'Architecture: @ARCH@' "$1"
}
check_board() {
    test "$(cat /tmp/sysinfo/board_name)" = '@BOARD@'
    test "$(cat /etc/glversion)" = '@FIRMWARE@'
    test "$(cat /etc/version.type)" = '@CHANNEL@'
    test "$(cat /etc/version.build)" = '@BUILD@'
    test "$(uname -r)" = '@KERNEL@'
    check_kernel /usr/lib/opkg/info/kernel.control
    test "$(cat /proc/sys/kernel/modules_disabled)" = 0
    test "$(readlink /usr/sbin/tailscale)" = /usr/sbin/tailscaled
    test -f /usr/sbin/tailscaled && test ! -L /usr/sbin/tailscaled || exit 1
    for tool in flock nft ip uci mount umount insmod rmmod sha256sum; do command -v "$tool" >/dev/null; done
    sha256sum -c - <<'PINS' >/dev/null
9dd24950ab86a7e18c583329071064daeced3a869b07bca048e4bb32794c45b9  /usr/bin/gl_tailscale
9dc31dc781e5864cc89e3e05181179f17d7d761fade0084e54fa394efde19a4d  /usr/lib/oui-httpd/rpc/tailscale
ac13b25baf91d87a973d730b39dc2a02d279d16096c952c5841cbfa6980eb2ae  /etc/init.d/tailscale
3900260d8e4a6304f96636c8dd92ad5cbaaf96fe7239e413e12a4272aa2b2638  /lib/modules/@KERNEL@/libchacha20poly1305.ko
1f0f781d9e06c8320fb6a0dd9808f870b233fcb6c779ccaad98ac491e1eb7188  /lib/modules/@KERNEL@/libcurve25519-generic.ko
PINS
}
idle() {
    test -z "$(pidof tailscaled tswgd || :)"
    test ! -e /sys/class/net/tailscale0
    test ! -e /sys/class/net/tailscale0-svc
    test ! -S /var/run/tailscale/tailscaled.sock
}
