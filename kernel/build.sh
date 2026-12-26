#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
set -eu
test "$#" = 2 || { echo "Usage: $0 INPUTS NEW_BUILD_DIR" >&2; exit 2; }
src=$(cd "$(dirname "$0")" && pwd)
inputs=$(cd "$1" && pwd)
# The build driver validates the profile and input digests before invoking us.
export LC_ALL=C
jobs=${JOBS:-4}
mkdir "$2"
work=$(cd "$2" && pwd)
cd "$work"
mkdir k
tar -xzf "$inputs/linux.tar.gz" -C k --strip-components=1
sh "$src/stage-module.sh" "$KERNEL" "$PATCHES" k tswg
# shellcheck source=/dev/null
. "$src/$PLATFORM/prepare.sh"
cd "$work/k"
make -j"$jobs" modules_prepare
make -j"$jobs" vmlinux modules
# Kernel diagnostics embed absolute source paths in the binary.
make -j"$jobs" M="$work/tswg" KBUILD_MODPOST_WARN= \
    KCFLAGS="$KCFLAGS -fmacro-prefix-map=$work/tswg=/tswg" modules
cd "$work"
cp tswg/tswg.ko .
CROSS="$CROSS_COMPILE" NO_RENAME=1 sh ow/scripts/strip-kmod.sh tswg.ko
"${CROSS_COMPILE}nm" -u tswg.ko > imports
awk 'NR==FNR {exported[$2]=1; next} {n++; if (!($NF in exported)) {print "Missing symbol", $NF; bad=1}} END {exit bad || !n}' k/Module.symvers imports
echo "$MODULE_SHA256  tswg.ko" | sha256sum -c -
