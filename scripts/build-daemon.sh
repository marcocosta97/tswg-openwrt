#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Run from the pinned Tailscale source root with the matching Go toolchain.
set -eu
test "$#" -eq 1 || { echo "Usage: $0 OUTPUT" >&2; exit 2; }
test ! -e "$1" && test ! -L "$1" || exit 1
revision=259bf03aa0a55c0e3e05ac722059d8f13ad4566a
version=$(cat VERSION.txt)
test "$version" = 1.105.0
tags=ts_include_cli,ts_omit_acme,ts_omit_drive,ts_omit_webclient,ts_omit_ssh,ts_omit_serve,ts_omit_oauthkey,ts_omit_relayserver,ts_omit_taildrop,ts_omit_systray,ts_omit_clientupdate
export CGO_ENABLED=0 GOTOOLCHAIN=local GOOS=linux GOARCH=mipsle GOMIPS=softfloat
# Refuse to attribute a different input tree or toolchain to this revision.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
compile() {
    go build -tags "$tags" -trimpath -buildvcs=false -ldflags="-s -w$1" -o "$2" ./cmd/tailscaled
}
compile '' "$tmp/base"
if command -v sha256sum >/dev/null; then
    hash=$(sha256sum "$tmp/base")
else
    hash=$(shasum -a 256 "$tmp/base")
fi
test "${hash%% *}" = 90daf1ecc4246dfd35248170455e595a43fbf6ceaba3abd85e64f7eb86547890
short="$version-tswg.alpha1"
long="$short-t$(printf '%.11s' "$revision")"
compile " -X tailscale.com/version.shortStamp=$short -X tailscale.com/version.longStamp=$long -X tailscale.com/version.gitCommitStamp=$revision" "$1"
