# SPDX-FileCopyrightText: 2026 Marco Costa
# SPDX-License-Identifier: BSD-3-Clause

# Compare only release tags that the installer supports. Prefix the sortable
# keys so awk cannot round long digit strings to floating point numbers.
upgrade_version() {
    installed=$(sed -n 's/^[[:space:]]*echo package=//p' "$base/tswg")
    new=@TAG@
    order=$(printf '%s\n%s\n' "$installed" "$new" | LC_ALL=C awk -F '[.-]' '
        function number(n) { return n ~ /^(0|[1-9][0-9]*)$/ && length(n) <= 9 }
        {
            if ($0 !~ /^v[0-9]+[.][0-9]+[.][0-9]+(-(alpha|beta|rc)[.][0-9]+)?$/) exit 1
            sub(/^v/, "", $1)
            if (!number($1) || !number($2) || !number($3) || (NF == 5 && !number($5))) exit 1
            rank = ($4 == "alpha" ? 0 : $4 == "beta" ? 1 : $4 == "rc" ? 2 : 3)
            key[NR] = sprintf("v%09d%09d%09d%d%09d", $1, $2, $3, rank, $5)
        }
        END {
            if (NR != 2 || !key[1] || !key[2]) exit 1
            if (key[1] < sprintf("v%09d%09d%09d%d%09d", 0, 1, 0, 0, 4)) { print "old"; exit }
            print (key[1] == key[2] ? "same" : key[1] < key[2] ? "upgrade" : "downgrade")
        }') || fail 'Unrecognized tswg version. Inspect the installation before updating.'
    test "$order" != old || fail 'In-place updates require alpha 4 or later'
    test "$order" != downgrade || fail "Refusing downgrade from $installed to $new"
}
