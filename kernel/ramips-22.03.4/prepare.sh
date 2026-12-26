#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
: "${inputs:?}"
work=$PWD
export KCFLAGS=-fno-caller-saves KBUILD_BUILD_VERSION=0
export KBUILD_BUILD_TIMESTAMP='Sun Apr 9 12:27:46 2023'
mkdir ow gl sdk
base=openwrt-sdk-22.03.4-ramips-mt7621_gcc-11.2.0_musl.Linux-x86_64/staging_dir
toolchain="toolchain-mipsel_24kc_gcc-11.2.0_musl"
tar -xJf "$inputs/sdk.tar.xz" -C sdk --strip-components=1 "$base/$toolchain" "$base/host/lib"
export STAGING_DIR="$work/sdk/staging_dir"
export PATH="$STAGING_DIR/$toolchain/bin:$PATH"
for pair in ow:ow gl:gl; do
    tar -xzf "$inputs/${pair%:*}.tar.gz" -C "${pair#*:}" --strip-components=1
done
tar -xzOf "$inputs/ikconfig.ipk" ./data.tar.gz |
    tar -xzOf - "./lib/modules/$KERNEL/configs.ko" |
    perl -0777 -ne 'print $1 if /IKCFG_ST(.+?)IKCFG_ED/s' | gzip -dc > stock.config
echo "$CONFIG_SHA256  stock.config" | sha256sum -c -

cd ow
gl=$work/gl/patches-22.03.4
for f in "$gl"/1013-* "$gl"/200[045679]-* "$gl"/2008-rs*; do
    patch --batch -F0 -p1 < "$f"
done
# Keep the BR_OFFLOAD branch in the OpenWrt 22.03.4 bridge callback.
sed -i '/^@@ -779,6 +779,28 @@/,+1 s/br_recalculate_neigh_suppress_enabled(br);/br_offload_port_state(p);/' target/linux/generic/hack-5.10/953-*.patch
t=$work/ow/target/linux
cd "$work/k"
cp -a "$t/generic/files/." "$t/ramips/files/." .
for d in "$t"/generic/backport-5.10 "$t"/generic/pending-5.10 "$t"/generic/hack-5.10 "$t"/ramips/patches-5.10; do
    for f in "$d"/*.patch; do
        patch --batch -F0 -p1 < "$f"
    done
done
cp ../stock.config .config
make olddefconfig
grep -qx 'CONFIG_GCC_VERSION=110200' .config
grep -qx 'CONFIG_STACKPROTECTOR=y' .config
