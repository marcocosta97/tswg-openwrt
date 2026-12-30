#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Run from the pinned Tailscale source root with the matching Go toolchain.
set -eu
out=${1:?Expected an empty output directory}
sup=$(cd "$(dirname "$0")/../supervisor" && pwd)
revision=${TS_REVISION:?}
: "${GOARCH:?}" "${BASE_SHA256:?}"
version=$(cat VERSION.txt)
test "$version" = 1.106.7
tags=ts_include_cli,ts_omit_acme,ts_omit_drive,ts_omit_webclient,ts_omit_ssh,ts_omit_serve,ts_omit_oauthkey,ts_omit_relayserver,ts_omit_taildrop,ts_omit_systray,ts_omit_clientupdate
export CGO_ENABLED=0 GOTOOLCHAIN=local GOOS=linux
mkdir "$out"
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
test "${hash%% *}" = "$BASE_SHA256"
short="$version-tswg.alpha7"
long="$short-t$(printf '%.11s' "$revision")"
compile " -X tailscale.com/version.shortStamp=$short -X tailscale.com/version.longStamp=$long -X tailscale.com/version.gitCommitStamp=$revision" "$out/tswgd"
go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$out/agent" \
    "$sup/alpha-policy.go" "$sup/alpha-supervisor_linux.go" "$sup/mango-entry_linux.go"
