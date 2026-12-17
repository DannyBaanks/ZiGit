#!/usr/bin/env bash
# Run Git v2.43.0's unmodified object and config tests against ZiGit.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
zigit=$(realpath "${1:-$root/zig-out/bin/zigit}")
src=$(cd "${2:-$HOME/.cache/zigit-upstream/git-2.43.0}" && pwd -P)
if [[ $# -gt 2 || ! -f $zigit || ! -x $zigit || ! -x $src/t/helper/test-tool ||
      $("$src/git" --version) != "git version 2.43.0" ]]; then
    echo "Usage: $0 [zigit-binary] [built-git-2.43.0-directory]" >&2
    exit 2
fi

skips=$(awk '
    /^[[:space:]]*(#|$)/ { next }
    $1 !~ /^(t100[367]|t1300|t140[0-3]|t1503|t1600|t210[2467]|t3006|t40(00|01|02|03|13|15|17|33|50|52))\.[1-9][0-9]*$/ || NF < 2 || seen[$1]++ {
        print FILENAME ":" FNR ": invalid or duplicate skip: " $0 > "/dev/stderr"
        exit 1
    }
    { print $1 }
' "$here/skips.txt")

mkdir -p "$root/.zig-cache"
tmp=$(mktemp -d "$root/.zig-cache/upstream.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir bin
cat >bin/git <<'WRAPPER'
#!/bin/sh
# t1006 also uses "git -C all-two cat-file ...".
while test "$1" = -C; do
    cd "$2" || exit 1
    shift 2
done
# Diff suites build their histories with Git, including unsupported
# setup operations such as read-tree --reset.
if test "${SUITE#t40}" != "$SUITE"; then
    case "$1" in
        diff|diff-tree|diff-files|diff-index) exec "$ZIGIT" "$@" ;;
        *) exec "$BUILT_GIT" "$@" ;;
    esac
fi
case "$1" in
    init) shift; exec "$ZIGIT" init -b "$GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME" "$@" ;;
    hash-object|cat-file|mktree|commit-tree|update-ref|symbolic-ref|check-ref-format|show-ref|rev-parse|for-each-ref|config|update-index|ls-files|read-tree|write-tree) exec "$ZIGIT" "$@" ;;
    *) exec "$BUILT_GIT" "$@" ;;
esac
WRAPPER
chmod +x bin/git

# v2.43.0 expands $GIT_TEST_INSTALLED/git unquoted for --exec-path.
bindir=$tmp/bin
if [[ $bindir == *[[:space:]]* ]]; then
    bindir=/proc/$$/cwd/bin
fi

status=0
for script in t1006-cat-file t1007-hash-object t1300-config t1400-update-ref t1401-symbolic-ref t1402-check-ref-format t1403-show-ref t1503-rev-parse-verify \
              t1600-index t2102-update-index-symlinks t2104-update-index-skip-worktree t2106-update-index-assume-unchanged t2107-update-index-basic \
              t1003-read-tree-prefix t3006-ls-files-long \
              t4000-diff-format t4001-diff-rename t4002-diff-basic t4003-diff-rename-1 t4013-diff-various \
              t4015-diff-whitespace t4017-diff-retval t4033-diff-patience t4050-diff-histogram t4052-stat-output; do
    (
        cd "$src/t" || exit 1
        env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp" \
            SUITE="$script" ZIGIT="$zigit" BUILT_GIT="$src/git" \
            GIT_TEST_INSTALLED="$bindir" GIT_TEST_EXEC_PATH="$src" \
            TEST_OUTPUT_DIRECTORY="$tmp" GIT_SKIP_TESTS="${skips//$'\n'/ }" \
            sh "./$script.sh" --root="$tmp" --no-color
    ) >"$script.log" 2>&1 || status=1

    counts="test-results/$script.counts"
    if [[ ! -s $counts ]]; then
        cat "$script.log" >&2
        echo "$script: no test counts" >&2
        status=1
        continue
    fi
    # Git's own "passed all" line includes skips. Check each TAP skip
    # against the manifest, then use test-lib's counters for the summary.
    awk -v script="$script" -v id="${script%%-*}" '
        FILENAME == ARGV[1] {
            if (index($1, id ".") == 1) expected[$1] = 1
            next
        }
        FILENAME == ARGV[2] {
            if (/^not ok /) print
            if (/^ok [0-9]+ # skip /) {
                key = id "." $2
                if (!(key in expected)) {
                    print "Unlisted skip:", $0 > "/dev/stderr"
                    bad = 1
                }
                delete expected[key]
                skipped++
            }
            next
        }
        { n[$1] = $2 }
        END {
            for (key in expected) {
                print "Unused skip:", key > "/dev/stderr"
                bad = 1
            }
            printf "%s: %d passed, %d failed, %d skipped\n", script, n["success"], n["failed"], skipped
            if (bad || !n["total"] || n["failed"] || n["success"] + skipped != n["total"]) exit 1
        }
    ' "$here/skips.txt" "$script.log" "$counts" || status=1
done
exit "$status"
