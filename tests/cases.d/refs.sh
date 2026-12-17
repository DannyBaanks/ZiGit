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
