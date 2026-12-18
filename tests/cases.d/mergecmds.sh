# Git must be able to consume ZiGit's REUC, including after index rewrites.
mergecmds_conflict() {
    merge_history && test_must_conflict git merge side >/dev/null
}
for hash in sha1 sha256; do
    t "mergecmds.reuc-$hash" exact 'export GIT_DEFAULT_HASH='"$hash"'
        mergecmds_conflict && echo fixed >f && $G add f &&
        git ls-files --resolve-undo && $G update-index --index-version=4 &&
        git ls-files --resolve-undo && git checkout -m -- f && git ls-files -u && cat f'
done
t mergecmds.reuc-delete exact 'mergecmds_conflict && rm f && $G add -u &&
    git ls-files --resolve-undo && git ls-files -s'
t mergecmds.reuc-partial exact 'merge_history && git rm -q f && git commit -qm deleted &&
    test_must_conflict git merge side >/dev/null && $G add f && git ls-files --resolve-undo'
t mergecmds.reuc-preserve exact 'mergecmds_conflict && git add f &&
    echo more >g && $G add g && $G write-tree && git ls-files --resolve-undo'

# The strategy commands run through $G itself (git, or zigit).
mergecmds_run() {
    $G "$@"
}
mergecmds_dump() {
    echo "status=$1"
    git rev-parse HEAD && git ls-files -s && git ls-files --resolve-undo && cat f
}
for cmd in merge-recursive merge-recursive-ours merge-recursive-theirs merge-subtree; do
    t "mergecmds.$cmd" exact 'merge_history && mergecmds_run '"$cmd"' root -- HEAD side; mergecmds_dump $?'
    t "mergecmds.$cmd-clean" exact 'merge_clean && mergecmds_run '"$cmd"' -- HEAD side && mergecmds_dump $? && cat g'
done
for arg in --ours --theirs --unknown; do
    t "mergecmds.recursive-$arg" exact 'merge_history && mergecmds_run merge-recursive '"$arg"' root -- HEAD side; mergecmds_dump $?'
done
t mergecmds.recursive-uptodate exact 'merge_history && mergecmds_run merge-recursive -- HEAD root && mergecmds_dump $?'
t mergecmds.recursive-badref exact 'merge_history && mergecmds_run merge-recursive root -- HEAD bad'
t mergecmds.recursive-unmerged exact 'mergecmds_conflict && mergecmds_run merge-recursive root -- HEAD side'
t mergecmds.recursive-staged exact 'merge_history && echo local >f && git add f &&
    mergecmds_run merge-recursive root -- HEAD side; mergecmds_dump $?'
t mergecmds.subtree exact 'rr_subtree && mergecmds_run merge-subtree root -- HEAD side && cat dir/f && git ls-files -s'
t mergecmds.recursive-subtree exact 'rr_subtree && mergecmds_run merge-recursive --subtree=dir root -- HEAD side && cat dir/f && git ls-files -s'
t mergecmds.resolve exact 'merge_clean && mergecmds_run merge-resolve root -- HEAD side && mergecmds_dump $?'
t mergecmds.octopus exact 'rr_octopus && mergecmds_run merge-octopus root -- HEAD side extra && mergecmds_dump $? && cat g h'
t mergecmds.octopus-ff exact 'rr_octopus && git reset -q --hard root &&
    mergecmds_run merge-octopus root -- HEAD side extra && mergecmds_dump $? && cat h'
for cmd in merge-recursive merge-resolve merge-octopus; do
    t "mergecmds.$cmd-arity" exact 'merge_history && mergecmds_run '"$cmd"' root -- HEAD'
done
mergecmds_lines() {
    git init -q && seq 10 >f && git add f && git commit -qm root && git branch root &&
    git checkout -qb side && sed -i "1s/.*/side/" f && git commit -qam side &&
    git checkout -q master && sed -i "10s/.*/main/" f && git commit -qam main
}
for cmd in merge-recursive merge-resolve; do
    t "mergecmds.$cmd-text" exact 'mergecmds_lines && mergecmds_run '"$cmd"' root -- HEAD side && mergecmds_dump $?'
done
mergecmds_script_conflict() {
    merge_history && git checkout -qb extra root && echo third >h && git add h &&
    git commit -qm extra && git checkout -q master &&
    mergecmds_run "$@"
    echo "status=$?"
    git ls-files -s && git ls-files --resolve-undo &&
    sed -E "s/^([<|>]{7}) \\.merge_file_[a-zA-Z0-9]{6}$/\\1 .merge_file_RANDOM/" f
}
t mergecmds.resolve-conflict exact 'mergecmds_script_conflict merge-resolve root -- HEAD side'
t mergecmds.octopus-stop exact 'mergecmds_script_conflict merge-octopus root -- HEAD side extra'
t mergecmds.octopus-last exact 'mergecmds_script_conflict merge-octopus root -- HEAD extra side'
mergecmds_cross() {
    a=$(git commit-tree HEAD: -p master -p side -m a) &&
    b=$(git commit-tree side: -p side -p master -m b) &&
    git checkout -q "$a"
}
t mergecmds.recursive-cross exact 'merge_history && mergecmds_cross &&
    mergecmds_run merge-recursive -- HEAD "$b"; mergecmds_dump $? && git show :1:f'
t mergecmds.recursive-bases exact 'merge_history && mergecmds_cross &&
    mergecmds_run merge-recursive master side -- HEAD "$b"; mergecmds_dump $? && git show :1:f'

mergecmds_tree() {
    git ls-files -s && git rev-parse HEAD &&
    mergecmds_run merge-tree --write-tree "$a" "$b" >output
    echo "status=$?"
    cat output && git show "$(head -1 output):f" && git ls-files -s && git rev-parse HEAD
}
t mergecmds.tree-cross known 'merge_history && mergecmds_cross && mergecmds_tree' 'merge-tree --write-tree has no virtual merge base for criss-cross histories (open)'
t mergecmds.tree-diff3 known 'merge_history && mergecmds_cross &&
    git config merge.conflictStyle diff3 && mergecmds_tree' 'merge-tree --write-tree has no virtual merge base for criss-cross histories (open)'
t mergecmds.tree-sha256 known 'export GIT_DEFAULT_HASH=sha256
    merge_history && mergecmds_cross && mergecmds_tree' 'merge-tree --write-tree has no virtual merge base for criss-cross histories (open)'
t mergecmds.tree-clean known 'merge_clean && mergecmds_cross &&
    mergecmds_tree' 'merge-tree --write-tree has no virtual merge base for criss-cross histories (open)'
t mergecmds.tree-nested known 'merge_history && mergecmds_cross &&
    left=$(git commit-tree master: -p "$a" -p "$b" -m left) &&
    right=$(git commit-tree side: -p "$b" -p "$a" -m right) &&
    a=$left && b=$right && mergecmds_tree' 'merge-tree --write-tree has no virtual merge base for criss-cross histories (open)'
t mergecmds.reuc-forget-staged exact 'rr_start && echo fixed >f && $G add f &&
    $G rerere && $G rerere forget f && rr_dump && git ls-files --resolve-undo && git rerere status'
for cmd in merge-recursive merge-resolve; do
    t "mergecmds.$cmd-dirty" exact 'merge_clean && echo local >f &&
        mergecmds_run '"$cmd"' root -- HEAD side; mergecmds_dump $?'
    t "mergecmds.$cmd-deleted" exact 'merge_history && git rm -q f && git commit -qm deleted &&
        mergecmds_run '"$cmd"' root -- HEAD side; echo $?; git ls-files -s; test ! -f f || cat f'
done
mergecmds_binary() {
    merge_clean && git checkout -q side && printf "other\0\n" >f && git commit -qam theirs &&
    git checkout -q master && printf "here\0\n" >f && git commit -qam here
}
t mergecmds.binary exact 'mergecmds_binary && mergecmds_run merge-recursive root -- HEAD side; mergecmds_dump $?'
t mergecmds.binary-theirs exact 'mergecmds_binary && mergecmds_run merge-recursive --theirs root -- HEAD side && mergecmds_dump $?'
