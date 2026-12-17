# shellcheck shell=bash disable=SC2016
# history supplies two commits, an annotated tag, a tree and two blobs.
ref_history() {
    history r "$@" && cd r &&
    git update-ref HEAD "$c2" &&
    git update-ref refs/tags/v1 "$tg" &&
    git update-ref refs/remotes/up/main "$c1" &&
    git symbolic-ref refs/remotes/up/HEAD refs/remotes/up/main
}
t refs.format exact '
    $G check-ref-format --normalize /refs//heads///main
    for x in a/b a/.x a/b.lock a/b. foo./x a..b/c foo/@{1} "a b/c" "a/b?" "a/b*" "a/b[" "a/b\\" a/@ @; do
        $G check-ref-format "$x"; echo "$x $?"
    done
    $G check-ref-format --allow-onelevel single; echo $?
    $G check-ref-format --allow-onelevel --no-allow-onelevel single; echo $?
    $G check-ref-format --refspec-pattern "a/b*/c"; echo $?
    $G check-ref-format --refspec-pattern "a*/b*/c"'
t refs.branch exact '$G check-ref-format --branch foo/bar && $G check-ref-format --branch -bad'
t refs.head exact 'ref_history && $G cat-file -p HEAD && $G commit-tree HEAD^{tree} -p master -m child'
t refs.suffixes exact 'ref_history && for x in v1^{} v1^{object} v1^{tag} v1^0 v1^{commit} v1^{tree} HEAD^ HEAD~1^{tree} up up/main "$b1^{blob}"; do $G cat-file -t "$x"; done'
t refs.wrong-kind exact 'ref_history && $G cat-file -t HEAD^{blob}'
t refs.ambiguous exact 'ref_history && git update-ref refs/tags/master "$b1" && $G cat-file -t master'
t refs.packed exact 'ref_history sha256 && git pack-refs --all && $G cat-file -p v1^ && git update-ref HEAD "$c1" && $G cat-file -p master'

t refs.log exact 'history r && cd r &&
    $G update-ref -m "  initial    message " HEAD "$c1" "" &&
    $G update-ref refs/heads/master "$c2" "$c1" &&
    $G update-ref HEAD "$c2" &&
    cat .git/logs/HEAD .git/logs/refs/heads/master && git rev-parse HEAD'
t refs.log-policy exact 'history r && cd r &&
    git config core.logAllRefUpdates false &&
    $G update-ref HEAD "$c1" &&
    $G update-ref --create-reflog refs/tags/x "$b1" &&
    $G update-ref -m change refs/tags/x "$b2" &&
    git config core.logAllRefUpdates always &&
    $G update-ref refs/tags/y "$tg" && cat .git/logs/refs/tags/{x,y}'
t refs.log-bare exact 'git init -q --bare r && cd r &&
    t=$(git mktree </dev/null) && c=$(git commit-tree "$t" -m initial) &&
    $G update-ref HEAD "$c" && find refs -type f && test ! -e logs &&
    git config core.logAllRefUpdates true &&
    $G update-ref -m log refs/remotes/up/test "$c" && cat logs/refs/remotes/up/test'
t refs.log-default exact 'history r && cd r && git config --unset core.logAllRefUpdates &&
    for ref in refs/notes/test refs/remotes/up/x refs/tags/v refs/heads/master; do $G update-ref "$ref" "$c1"; done &&
    cat .git/logs/refs/{notes/test,remotes/up/x,heads/master} .git/logs/HEAD'
t refs.delete exact 'ref_history && git pack-refs --all &&
    $G update-ref refs/heads/master "$c1" &&
    $G update-ref -d -m bye HEAD "$c1" &&
    cat .git/logs/HEAD .git/packed-refs && git show-ref &&
    $G update-ref -d refs/tags/v1 && cat .git/packed-refs'
t refs.prune exact 'ref_history && $G update-ref refs/heads/a/b/c HEAD &&
    $G update-ref -d refs/heads/a/b/c && find .git/refs .git/logs | sort'
t refs.stale exact 'ref_history && $G update-ref HEAD "$c1" "$c1"'
t refs.stale-delete exact 'ref_history && $G update-ref -d refs/heads/master "$c1"'
t refs.missing-old exact 'history r && cd r && $G update-ref HEAD "$c2" "$c1"'
t refs.already exact 'ref_history && $G update-ref HEAD "$c1" ""'
t refs.invalid-new exact 'ref_history && $G update-ref HEAD bogus'
t refs.invalid-old exact 'ref_history && $G update-ref HEAD "$c1" bogus'
t refs.bad-name exact 'ref_history && $G update-ref refs/heads/../foo HEAD'
t refs.noncommit exact 'ref_history && $G update-ref HEAD "$b1"'
t refs.missing exact 'ref_history && $G update-ref refs/foo 1234567890123456789012345678901234567890'
t refs.lock exact 'ref_history && echo keep >.git/refs/heads/master.lock && $G update-ref HEAD "$c1"; echo $?; cat .git/refs/heads/master.lock .git/logs/HEAD'
t refs.packed-lock exact 'ref_history && git pack-refs --all && touch .git/packed-refs.lock && $G update-ref -d refs/tags/v1'
t refs.df exact 'ref_history && git pack-refs --all && $G update-ref refs/heads/master/sub HEAD'
t refs.detached exact 'ref_history sha256 && $G update-ref --no-deref HEAD "$c1" "$c2" &&
    cat .git/logs/HEAD && git rev-parse master HEAD && $G symbolic-ref -q HEAD'
t refs.symref exact 'ref_history && $G symbolic-ref refs/heads/alias refs/heads/master &&
    $G symbolic-ref -m switch HEAD refs/heads/alias &&
    $G symbolic-ref HEAD && $G symbolic-ref --no-recurse HEAD && $G symbolic-ref --short HEAD &&
    cat .git/logs/{HEAD,refs/heads/alias} && $G symbolic-ref HEAD refs/heads/master &&
    $G symbolic-ref -d refs/heads/alias && git show-ref'
t refs.sym-depth exact 'ref_history && for i in {1..4}; do git symbolic-ref refs/$i refs/$((i+1)); done &&
    $G symbolic-ref refs/1 && git symbolic-ref refs/5 refs/6 && $G symbolic-ref refs/1'
t refs.sym-lock exact 'ref_history && touch .git/HEAD.lock && $G symbolic-ref HEAD refs/heads/x'
t refs.sym-bad exact 'ref_history && $G symbolic-ref HEAD outside'
t refs.sym-real exact 'ref_history && $G symbolic-ref -d refs/heads/master'
t refs.sym-dangling exact 'ref_history && $G symbolic-ref TEST refs/heads/missing && $G symbolic-ref --short TEST && $G symbolic-ref -d TEST'
t refs.show exact 'ref_history && git pack-refs --all &&
    $G show-ref --head -d && $G show-ref --tags --hash=6 -d &&
    $G show-ref --heads -s && $G show-ref up/main && $G show-ref --verify refs/tags/v1 HEAD'
t refs.show-verify exact 'ref_history && $G show-ref --verify -q master; echo $?; $G show-ref --verify master'
t refs.show-exists exact 'ref_history && git symbolic-ref refs/dangling refs/heads/missing &&
    for name in refs/heads/master refs/dangling HEAD refs/heads missing; do $G show-ref --exists "$name"; echo $?; done'
t refs.show-bad exact 'ref_history && printf "%040d\n" 1 >.git/refs/tags/missing && $G show-ref --verify refs/tags/missing'
t refs.show-loose exact 'ref_history && git pack-refs --all && git update-ref refs/tags/v1 "$b1" && $G show-ref -d'
t refs.rev exact 'ref_history && git pack-refs --all &&
    $G rev-parse HEAD @ v1 v1^{} v1^1 v1~ HEAD~0 HEAD^^{tree} up refs/remotes/up/main &&
    $G rev-parse --short HEAD && $G rev-parse --short=9 v1 &&
    $G rev-parse --symbolic-full-name HEAD v1 up HEAD^0 && $G rev-parse --abbrev-ref HEAD up v1'
t refs.rev-verify exact 'ref_history && $G rev-parse --verify HEAD~1 && $G rev-parse -q --verify HEAD~2; echo $?; $G rev-parse --verify HEAD master'
t refs.rev-unborn exact 'git init -q r && cd r && $G rev-parse HEAD'
t refs.rev-ambiguous exact 'ref_history && git tag master "$c1" && $G rev-parse master && $G rev-parse --abbrev-ref HEAD master'
t refs.rev-path exact 'ref_history && mkdir -p a/b &&
    for d in . a/b .git; do (cd "$d" && $G rev-parse --git-dir --absolute-git-dir --is-bare-repository --is-inside-work-tree --show-prefix --git-path HEAD); done &&
    cd a/b && $G rev-parse --show-toplevel'
t refs.rev-bare exact 'git init -q --bare r && cd r && $G rev-parse --git-dir --absolute-git-dir --is-bare-repository --is-inside-work-tree --show-prefix --git-path refs/heads && $G rev-parse --show-toplevel'
t refs.checkout exact 'ref_history && git checkout -q -f --detach HEAD^ && git checkout -q master && $G check-ref-format --branch @{-1} && $G check-ref-format --branch @{-2}'
t refs.log-index exact 'ref_history && git update-ref HEAD "$c1" && $G rev-parse HEAD@{1} master@{0} && $G rev-parse --verify -q master@{3}'
t refs.tree-path exact 'ref_history && $G cat-file blob HEAD:sub/inner.txt && $G rev-parse v1^:hello.txt'
t refs.checkout-ceiling exact 'ref_history && git checkout -q -f --detach HEAD^ && mkdir outside && cd outside && GIT_CEILING_DIRECTORIES="$(cd .. && pwd)" $G check-ref-format --branch @{-1}'
t refs.stdin exact 'ref_history && printf "start\ncreate refs/heads/a HEAD^\nupdate refs/tags/z v1\nverify HEAD $c2\nprepare\ncommit\n" | $G update-ref -m batch --stdin && git show-ref && cat .git/logs/refs/heads/a'
t refs.stdin-abort exact 'ref_history && printf "start\ncreate refs/heads/aa/b HEAD\nprepare\nabort\nstart\ndelete refs/tags/v1\n" | $G update-ref --stdin && find .git/refs .git/logs | sort'
t refs.stdin-stale exact 'ref_history && printf "create refs/heads/a HEAD\nupdate refs/heads/master HEAD HEAD^\n" | $G update-ref --stdin'
t refs.stdin-dup exact 'ref_history && printf "update refs/heads/master HEAD\noption no-deref\nupdate HEAD HEAD^\n" | $G update-ref --stdin'
t refs.stdin-sym exact 'ref_history && git symbolic-ref refs/heads/alias refs/heads/master && printf "update refs/heads/master HEAD\nupdate refs/heads/alias HEAD^\n" | $G update-ref --stdin'
t refs.stdin-z exact 'ref_history && printf "%s\0" "create refs/heads/new" HEAD "delete refs/tags/v1" "" "update refs/new" HEAD "" "verify refs/heads/master" HEAD | $G update-ref -z --stdin && git show-ref'
t refs.stdin-zempty exact 'ref_history && printf "%s\0" "create refs/heads/a" "" | $G update-ref -z --stdin'
t refs.stdin-quote exact 'ref_history && printf "create \"refs/heads/m\" \"m\\\\141ster\"\n" | $G update-ref --stdin && git rev-parse m'
t refs.stdin-large exact 'ref_history && (ulimit -n 32; for i in {1..40}; do echo "create refs/heads/n$i HEAD"; done | $G update-ref --stdin) && git rev-parse n40'
t refs.log-date exact 'history r && cd r &&
    GIT_COMMITTER_DATE="2005-05-26 23:30" $G update-ref HEAD "$c1" -m initial &&
    GIT_COMMITTER_DATE="2005-05-26 23:35" $G update-ref HEAD "$c2" &&
    cat .git/logs/{HEAD,refs/heads/master} && $G rev-parse "master@{May 26 2005 23:31}" "master@{2005-05-25}" && $G cat-file blob "master@{2005-05-26 23:32}:hello.txt"'
t refs.log-gap exact 'ref_history && printf "%s %s A <a@b> 1117150320 -0500\n%s %s A <a@b> 1117150380 -0500\n" "$c2" "$c1" "$c2" "$c1" > .git/logs/refs/heads/master &&
    $G rev-parse "master@{2005-05-26 23:32:12}" "master@{May 28 2005}"'
t refs.each exact 'ref_history && git pack-refs --all && git update-ref refs/heads/sub/name "$c1" &&
    $G for-each-ref && $G for-each-ref --sort=refname --format="%(refname) %(refname:short) %(objectname:short) %(objecttype) %(symref) %09%%"'
t refs.each-pattern exact 'ref_history && git update-ref refs/heads/sub/name "$c1" &&
    $G for-each-ref refs/heads && $G for-each-ref "refs/heads/*" "refs/tags/v?" &&
    $G for-each-ref --sort=-refname "refs/**/[mn]*"'
t refs.each-ambiguous exact 'ref_history && git tag master "$c1" && $G for-each-ref --format="%(objectname:short=5) %(refname:short) %(symref:short)"'
t refs.each-invalid exact 'ref_history && $G for-each-ref --format="%(notanatom)"'
t refs.safe-delete exact 'ref_history && $G update-ref -d config; echo $?; $G update-ref -d logs/HEAD; echo $?; cat .git/config .git/logs/HEAD'
t refs.broken exact 'ref_history && echo broken >.git/refs/heads/bad && $G for-each-ref; $G symbolic-ref -q refs/heads/bad; echo $?; $G update-ref -d refs/heads/bad'
t refs.bad-policy exact 'ref_history && git config core.logAllRefUpdates junk && $G update-ref HEAD "$c1"'
t refs.batch-df exact 'ref_history && printf "create refs/heads/p/n HEAD\ncreate refs/heads/p HEAD\n" | $G update-ref --stdin'
t refs.head-lock exact 'ref_history && echo keep >.git/HEAD.lock && $G update-ref refs/heads/master "$c1"; echo $?; cat .git/HEAD.lock .git/refs/heads/master .git/logs/HEAD'
t refs.log-readonly exact 'ref_history && chmod a-w .git/logs/refs/heads &&
    { $G update-ref refs/heads/unwritable HEAD; echo $?; chmod u+w .git/logs/refs/heads; git show-ref; }'
t refs.ref-readonly exact 'ref_history && chmod a-w .git/refs/heads &&
    { $G update-ref HEAD "$c1"; echo $?; chmod u+w .git/refs/heads; cat .git/logs/HEAD .git/refs/heads/master; }'
