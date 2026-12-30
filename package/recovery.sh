# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

# Move the whole verified tree out of the live namespace before deleting files.
# Keep the ownership marker until the last unlink, including after a power loss.
finish_removal() {
    test -d "$removing" && test ! -L "$removing" || fail 'Invalid removal directory'
    if test -n "$(ls -A "$removing")"; then
        test -f "$removing/.installed" && test ! -L "$removing/.installed" &&
            test "$(cat "$removing/.installed")" = '@NAME@' || fail 'Unrecognized removal directory'
        package_entries "$removing"
        rm -f "$removing/NOTICE" "$removing/agent" "$removing/init" "$removing/tswg" \
            "$removing/tswg.ko" "$removing/tswgd" "$removing/.original" "$removing/.rollback"
        rm "$removing/.installed"
    fi
    rmdir "$removing"
}
retire() {
    absent "$removing" || fail 'Finish interrupted cleanup with install.sh recover'
    printf '%s\n' '@NAME@' >"$1/.installed"
    mv "$1" "$removing"
    sync
    finish_removal
}
remove_links() {
    for link in /etc/init.d/tswg /usr/sbin/tswg; do
        absent "$link" && continue
        case "$link" in
            /etc/init.d/tswg) target=$base/init ;;
            *) target=$base/tswg ;;
        esac
        test "$(readlink "$link")" = "$target" || fail "Unexpected link: $link"
        rm "$link"
    done
}
verify_previous() {
    package_tree "$previous"
    test -s "$base/.rollback" && test ! -L "$base/.rollback" || fail 'No pending update'
    expected=$(cat "$base/.rollback")
    actual=$(package_digest "$previous")
    test "$expected" = "$actual" || fail 'Rollback package changed. Inspect before continuing.'
}
recover_package() {
    check_board
    if absent "$base"; then
        disabled
        if ! absent "$previous" || ! absent "$boot" || mounted; then
            fail 'Missing live installation. Inspect before continuing.'
        fi
        if ! absent "$removing"; then finish_removal; fi
        remove_links
        echo 'No installed package. Run the installer to install tswg.'
        return
    fi
    installed_tree
    if ! absent "$removing"; then
        absent "$previous" || fail 'Ambiguous cleanup state'
        finish_removal
    fi
    if ! absent "$previous"; then
        if ! absent "$base/.rollback"; then
            verify_previous
            echo 'Update pending. Check the tunnel before tswg confirm or use tswg rollback.'
            return
        fi
        # Before exchange and after rollback the marker is on the candidate.
        package_tree "$previous" candidate
        expected=$(cat "$previous/.rollback")
        actual=$(package_digest "$base")
        test "$expected" = "$actual" || fail 'Unverified previous installation'
        if test -s "$previous/.installed" &&
           test "$(cat "$previous/.installed")" = "$(package_digest "$previous")"; then
            retire "$previous"
        else
            # Older releases lack a candidate manifest. Keep the unverified tree.
            saved=$(mktemp -d /usr/libexec/.tswg-saved.XXXXXX)
            mv "$previous" "$saved/package"
            echo "Unverified candidate preserved in $saved. Inspect before reclaiming space."
        fi
    elif ! absent "$base/.rollback"; then
        # Confirmation removed the backup but did not unlink its manifest.
        awk 'BEGIN {split("NOTICE agent init tswg tswg.ko tswgd", names)}
             length($1)!=64 || $1 !~ /^[0-9a-f]+$/ || NF!=2 || $2!=names[NR] {bad=1}
             END {exit (bad || NR!=6)}' "$base/.rollback" || fail 'Invalid rollback record'
        rm "$base/.rollback"
        echo 'The previous package is no longer available.'
    fi
    echo 'Package layout consistent. Check tswg status before continuing.'
}
