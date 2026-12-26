#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

set -eu

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 VERSION PATCHSET /path/to/linux /path/to/new/module-dir" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")" && pwd)
case "$2" in ''|*[!0-9.]*|.*) exit 2 ;; esac
patches="$root/patches/$2"
grep -Fxq -- "$1" "$patches/versions"
source=$(cd "$3" && pwd)
version=$(awk '
    /^VERSION = /      { major = $3 }
    /^PATCHLEVEL = /   { minor = $3 }
    /^SUBLEVEL = /     { patch = $3 }
    /^EXTRAVERSION = ./ {exit 1}
    END { print major "." minor "." patch }
' "$source/Makefile")
test "$version" = "$1"
mkdir "$4"
cp -R "$source/drivers/net/wireguard/." "$4/"
cd "$4"
for patch in "$patches"/*.patch; do
    patch -p1 --batch --forward --fuzz=0 < "$patch"
done
