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
