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
