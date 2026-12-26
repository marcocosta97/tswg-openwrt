# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
fail() { echo "$*" >&2; exit 1; }

# Read the installed control file directly. opkg may be locked at boot.
field() {
    awk -v key="$1:" '$1==key {n++; if (NF==2) value=$2}
        END {if(n==1) print value}' /usr/lib/opkg/info/kernel.control 2>/dev/null || :
}
detect() {
    board=$(cat /tmp/sysinfo/board_name 2>/dev/null || :)
    firmware=$(cat /etc/glversion 2>/dev/null || :)
    channel=$(cat /etc/version.type 2>/dev/null || :)
    build=$(cat /etc/version.build 2>/dev/null || :)
    kernel=$(uname -r)
    abi=$(field Version)
    arch=$(field Architecture)
    detected="${board:-Unknown} ${firmware:-Unknown} ${channel:-Unknown} ${build:-Unknown} ${kernel:-Unknown} ${abi:-Unknown} ${arch:-Unknown}"
    if test "$(field Package)" != kernel || test -z "$board" || test -z "$firmware" ||
       test -z "$channel" || test -z "$build" || test -z "$abi" || test -z "$arch"; then
        fail "Missing or ambiguous firmware/kernel metadata. Detected $detected"
    fi
}
