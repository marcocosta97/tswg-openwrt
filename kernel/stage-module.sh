#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 /path/to/linux-5.10.176 /path/to/new/module-dir" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")" && pwd)
source=$(cd "$1" && pwd)
version=$(awk '
    /^VERSION = /      { major = $3 }
    /^PATCHLEVEL = /   { minor = $3 }
    /^SUBLEVEL = /     { patch = $3 }
    END { print major "." minor "." patch }
' "$source/Makefile")
test "$version" = 5.10.176
mkdir "$2"
cp -R "$source/drivers/net/wireguard/." "$2/"
cd "$2"
for patch in "$root"/patches/*.patch; do
    patch -p1 --batch --forward --fuzz=0 < "$patch"
done
