#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
test "$#" = 2 || { echo "Usage: $0 INPUTS NEW_BUILD_DIR" >&2; exit 2; }
src=$(cd "$(dirname "$0")" && pwd)
inputs=$(cd "$1" && pwd)
export LC_ALL=C ARCH=mips CROSS_COMPILE=mipsel-openwrt-linux-musl-
export KCFLAGS=-fno-caller-saves KBUILD_BUILD_VERSION=0
export KBUILD_BUILD_TIMESTAMP='Sun Apr 9 12:27:46 2023'
jobs=${JOBS:-4}

(cd "$inputs" && awk '{print $1 "  " $2}' "$src/inputs" | sha256sum -c -)
mkdir "$2"
work=$(cd "$2" && pwd)
cd "$work"
mkdir k ow gl sdk
base=openwrt-sdk-22.03.4-ramips-mt7621_gcc-11.2.0_musl.Linux-x86_64/staging_dir
toolchain="toolchain-mipsel_24kc_gcc-11.2.0_musl"
tar -xJf "$inputs/sdk.tar.xz" -C sdk --strip-components=1 "$base/$toolchain" "$base/host/lib"
export STAGING_DIR="$work/sdk/staging_dir"
export PATH="$STAGING_DIR/$toolchain/bin:$PATH"
for pair in linux:k ow:ow gl:gl; do
    tar -xzf "$inputs/${pair%:*}.tar.gz" -C "${pair#*:}" --strip-components=1
done
sh "$src/stage-module.sh" k tswg
tar -xzOf "$inputs/ikconfig.ipk" ./data.tar.gz |
    tar -xzOf - ./lib/modules/5.10.176/configs.ko |
    perl -0777 -ne 'print $1 if /IKCFG_ST(.+?)IKCFG_ED/s' | gzip -dc > mg1300.config
echo 'c18f6fe727df774e8bc214e5a35680773e2a91ea93aed7162d42d6bb2c83d6c6  mg1300.config' | sha256sum -c -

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
cp ../mg1300.config .config
make olddefconfig
grep -qx 'CONFIG_GCC_VERSION=110200' .config
grep -qx 'CONFIG_STACKPROTECTOR=y' .config
make -j"$jobs" modules_prepare
make -j"$jobs" vmlinux modules
# Kernel diagnostics embed absolute source paths in the binary.
make -j"$jobs" M="$work/tswg" KBUILD_MODPOST_WARN= \
    KCFLAGS="$KCFLAGS -fmacro-prefix-map=$work/tswg=/tswg" modules
cd "$work"
cp tswg/tswg.ko .
CROSS="$CROSS_COMPILE" NO_RENAME=1 sh ow/scripts/strip-kmod.sh tswg.ko
echo 'bcd0a4bd8b93cad45618d8b2074152bbd90c471873fcec0be47bfc7b25555b93  tswg.ko' | sha256sum -c -
