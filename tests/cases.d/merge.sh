# Build the fixture entirely with the oracle.
merge_history() {
    git init -q &&
    echo root >f && git add f && git commit -qm root &&
    git branch root && git checkout -qb side &&
    echo side >f && git commit -qam side &&
    git checkout -q master &&
    echo main >f && git commit -qam main
}
t merge.base exact '
    merge_history &&
    $G merge-base master side &&
    $G merge-base --independent root master side root &&
    $G merge-base --octopus root side master &&
    $G merge-base --is-ancestor root side &&
    $G merge-base --is-ancestor side master'
t merge.crisscross exact '
    merge_history &&
    a=$(git commit-tree HEAD: -p master -p side -m a) &&
    b=$(git commit-tree HEAD: -p side -p master -m b) &&
    $G merge-base --all "$a" "$b" &&
    $G merge-base --all "$b" "$a"'
t merge.fork exact '
    merge_history && git branch old side && git branch -f side root &&
    $G merge-base --fork-point side old'
merge_inputs() {
    printf "a\nb\nc\nd\ne\nf\ng\n" >base
    sed "1s/a/A/;7s/g/G/" base >ours
    sed "1s/a/X/;7s/g/Y/" base >theirs
}
for style in '--diff3' '--zdiff3' '--ours' '--theirs' '--union' '-q'; do
    t "merge.file${style}" exact "merge_inputs && \$G merge-file -p $style -L left -L ancestor -L right --marker-size=5 ours base theirs"
done
t merge.file-clean exact '
    merge_inputs && sed "4s/d/DD/" base >theirs &&
    $G merge-file ours base theirs && cat ours'
t merge.file-nolf exact '
    printf x >a && printf y >b && printf z >c &&
    $G merge-file -p a b c'
t merge.file-binary exact '
    printf "a\0" >a && $G merge-file -p a a a'
t merge.file-objects exact '
    git init -q && merge_inputs && git add base ours theirs &&
    $G merge-file --object-id :ours :base :theirs'
t merge.read exact '
    merge_history && $G read-tree -m root master side &&
    $G ls-files -u && $G diff && $G diff --cached'
t merge.read-update exact '
    merge_history && git checkout -q side && echo new >g && git add g &&
    git commit -qm g && git checkout -q master &&
    $G read-tree -mu root master side && cat f g && $G ls-files -s'
t merge.combined exact '
    merge_history && (git merge side >out || test $? = 1) &&
    $G diff && $G diff --name-status && $G diff --cached --name-only'
