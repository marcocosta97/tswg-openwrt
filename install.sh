#!/bin/sh
# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause
# Keep the self-extracting archive on disk. It reads its payload from $0.
set -eu
umask 077

main() {
    action=${1-install}
    case "$action" in
        -h|--help)
            echo 'Usage: sh install.sh [install|check|verify] [-]'
            echo 'Example: sh install.sh verify - < mango-1087-alpha1.run'
            exit 0 ;;
        install|check|verify) ;;
        *) echo 'Unknown action. Run sh install.sh --help' >&2; exit 2 ;;
    esac
    test "$#" -le 2 || exit 2
    url=https://github.com/marcocosta97/tswg-openwrt/releases/download/v0.1.0-alpha.1/mango-1087-alpha1.run
    digest=63bd780946e638508a9ff9a5054a6832e61e071d3e6155ecd10c826ca441f033

    tmp=$(mktemp -d /tmp/tswg-download.XXXXXX)
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    if test "$#" = 2; then
        test "$2" = - || exit 2
        cat >"$tmp/alpha.run"
    else
        curl -fSL --proto '=https' --proto-redir '=https' --connect-timeout 15 \
            --max-time 300 -o "$tmp/alpha.run" "$url"
    fi
    printf '%s  %s\n' "$digest" "$tmp/alpha.run" | sha256sum -c -
    test "$action" = verify || sh "$tmp/alpha.run" "$action"
}

main "$@"
