#!/usr/bin/env bash
# Optional additional local sources: /path/to/repo or /path/to/repo@<full SHA-1>.
source tests/bench-fixture.sh

compare() {
    "$z" "$@" > ../actual
    git --no-optional-locks -C ../oracle "$@" > ../expected
    cmp ../expected ../actual || { diff -u ../expected ../actual | head -40; return 1; }
}

check() {
    echo "$label $1"
    rm -rf ../oracle
    cp -a . ../oracle
    git --no-optional-locks -C ../oracle fsck --full --strict
    compare log --format=%H%n%T%n%P
    compare status --porcelain=v2
    compare for-each-ref '--format=%(refname)'
    mapfile -t names < ../expected
    compare rev-parse HEAD "${names[@]}"
}

exercise() (
    label=$1
    "$z" clone "$2" work
    cd work
    check clone
    branch=$("$z" rev-parse --abbrev-ref HEAD)
    tip=$("$z" rev-parse HEAD)
    # A detached source (e.g. a gate worktree) clones detached; `checkout HEAD`
    # could not return to the tip, so give the tip a branch first.
    if [ "$branch" = HEAD ]; then
        branch=selfhost-detached-tip
        "$z" checkout -q -b "$branch"
        check detached-branch
    fi
    test "$tip" = "$3"
    compare log -n 30 --format=%H%x09%s
    compare log -n 10 --oneline
    "$z" rev-list --first-parent HEAD > ../history
    old=$(tail -1 ../history)
    test "$old" != "$tip"
    compare diff --no-renames --name-status "$old" "$tip"
    check history
    "$z" checkout "$old"
    test "$("$z" rev-parse HEAD)" = "$old"
    check old
    "$z" checkout "$branch"
    test "$("$z" rev-parse HEAD)" = "$tip"
    check back
    "$z" branch selfhost-test-side
    "$z" checkout selfhost-test-side
    check branch
    test ! -e selfhost-test.txt
    test ! -L selfhost-test.txt
    echo 'Self-hosting test' > selfhost-test.txt
    check edit
    "$z" add selfhost-test.txt
    check add
    "$z" commit -m 'Record self-hosting test'
    check commit
    side=$("$z" rev-parse HEAD)
    "$z" checkout "$branch"
    "$z" merge --no-ff -m 'Merge self-hosting test' selfhost-test-side
    test "$("$z" rev-parse HEAD^1)" = "$tip"
    test "$("$z" rev-parse HEAD^2)" = "$side"
    grep -qx 'Self-hosting test' selfhost-test.txt
    check merge
    "$z" gc
    check gc
    "$z" repack -ad
    check repack
    "$z" fsck --full --strict
    check fsck
    test -z "$("$z" status --porcelain=v2)"
    echo "PASS $label $tip"
)

run_source() {
    local source=$2
    exercise "$1" "$source" "$(git -C "$source" rev-parse HEAD)"
    rm -rf work oracle
}

run_source ZiGit "$root"
stress
run_source stress "$scratch/stress"
for spec in "$@"; do
    [[ $spec == /* ]] || spec=$root/$spec
    if [[ $spec =~ ^(.+)@([0-9a-f]{40})$ ]]; then
        path=${BASH_REMATCH[1]}
        revision=${BASH_REMATCH[2]}
        git init -q --bare -b main source
        git -C source fetch -q --no-tags "$path" "$revision:refs/heads/main"
    else
        path=$spec
        git clone -q --bare --no-local --single-branch --no-tags "$path" source
    fi
    run_source "$(basename "$path")" "$scratch/source"
    rm -rf source
done
