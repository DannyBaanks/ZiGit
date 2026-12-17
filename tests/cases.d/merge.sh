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
merge_clean() {
    merge_history && git reset -q --hard root &&
    echo other >g && git add g && git commit -qm other
}
merge_check() {
    git log -1 --format=raw && git reflog -1 --format=%gs &&
    git ls-files -s && cat f
}
t merge.ff exact '
    merge_history && git reset -q --hard root &&
    $G merge --ff-only side && $G merge side && cat .git/ORIG_HEAD && merge_check'
t merge.noff exact '
    merge_history && git reset -q --hard root &&
    $G merge --no-ff -m custom side && merge_check'
t merge.clean exact '
    merge_clean && $G merge --no-edit side && merge_check'
t merge.ff-only exact '
    merge_clean && $G merge --ff-only side'
t merge.conflict exact '
    merge_history && $G merge side; echo $?; cat f .git/MERGE_{HEAD,MSG,MODE} .git/AUTO_MERGE && $G ls-files -u && $G diff'
t merge.add-add exact '
    merge_clean && git checkout -q side && echo theirs >g && git add g && git commit -qm add &&
    git checkout -q master && $G merge side; echo $?; cat g .git/MERGE_MSG && git ls-files -u'
t merge.modify-delete exact '
    merge_history && git rm -q f && git commit -qm delete &&
    $G merge side; echo $?; cat f .git/MERGE_MSG && git ls-files -u'
t merge.abort exact '
    merge_history && ($G merge side || test $? = 1) && $G merge --abort && merge_check'
t merge.continue exact '
    merge_history && ($G merge side || test $? = 1) && echo resolved >f && $G add f &&
    GIT_EDITOR=true $G merge --continue && merge_check'
t merge.no-commit exact '
    merge_clean && $G merge --no-commit side && cat .git/MERGE_MSG .git/AUTO_MERGE && merge_check'
t merge.squash exact '
    merge_history && git reset -q --hard root &&
    $G merge --squash side && cat .git/SQUASH_MSG && merge_check'
t merge.squash-diverged exact '
    merge_clean && $G merge --squash side && cat .git/SQUASH_MSG && merge_check'
t merge.rename exact '
    merge_history && git reset -q --hard root &&
    git mv f moved && git commit -qm rename &&
    $G merge --no-edit side && git log -1 --format=raw && git ls-files -s && cat moved'
t merge.squash-conflict exact '
    merge_history && $G merge --squash side; echo $?; cat .git/{MERGE_MSG,SQUASH_MSG} && cat f'
t merge.in-file exact '
    merge_history && git reset -q --hard root && merge_inputs && cp base f && git commit -qam start &&
    git checkout -qb edit && sed -i "1s/a/aa/" f && git commit -qam first &&
    git checkout -q master && sed -i "7s/g/gg/" f && git commit -qam last &&
    $G merge --no-edit edit && merge_check'
merge_series() {
    merge_history && git checkout -q side &&
    echo extra >h && git add h && git commit -qm extra &&
    git checkout -q master
}
t merge.pick exact '
    merge_clean && $G cherry-pick -x side && merge_check'
t merge.pick-n exact '
    merge_clean && $G cherry-pick -n side && cat .git/MERGE_MSG && merge_check'
t merge.pick-many exact '
    merge_series && git reset -q --hard root &&
    $G cherry-pick -x root..side && git log -2 --format=raw && merge_check'
t merge.pick-conflict exact '
    merge_history && $G cherry-pick side; echo $?; cat f .git/{CHERRY_PICK_HEAD,MERGE_MSG,AUTO_MERGE} && git ls-files -u'
t merge.pick-abort exact '
    merge_history && ($G cherry-pick side || test $? = 1) && $G cherry-pick --abort && merge_check'
t merge.pick-continue exact '
    merge_history && ($G cherry-pick -x side || test $? = 1) && echo solved >f && git add f &&
    GIT_EDITOR=true $G cherry-pick --continue && merge_check'
t merge.pick-sequence exact '
    merge_series && ($G cherry-pick -x side^ side || test $? = 1) &&
    cat .git/sequencer/* && $G cherry-pick --skip && merge_check'
t merge.pick-rollback exact '
    merge_series && ($G cherry-pick side side^ || test $? = 1) &&
    cat .git/sequencer/* && $G cherry-pick --abort && merge_check'
t merge.revert exact '
    merge_history && $G revert --no-edit HEAD && merge_check'
t merge.revert-many exact '
    merge_series && git checkout -q side &&
    $G revert --no-edit HEAD HEAD^ && git log -2 --format=raw && merge_check'
t merge.revert-n exact '
    merge_history && $G revert -n HEAD && cat .git/{MERGE_MSG,REVERT_HEAD} && merge_check'
t merge.revert-continue exact '
    merge_history && ($G revert side || test $? = 1) && cat .git/{REVERT_HEAD,MERGE_MSG} &&
    echo solved >f && git add f && GIT_EDITOR=true $G revert --continue && merge_check'
t merge.mainline exact '
    merge_clean && git merge -q -m join side && $G revert -m 1 HEAD && merge_check'
t merge.pick-root exact '
    merge_history && git checkout -q --orphan fresh && git rm -q -rf . &&
    $G cherry-pick root && git log -1 --format=raw && git ls-files -s'
t merge.signoff exact '
    merge_clean && $G cherry-pick -s side && git log -1 --format=raw'
merge_rebased() {
    git log -1 --format=raw && git reflog -3 --format=%gs &&
    git reflog master -1 --format=%gs && cat .git/{HEAD,ORIG_HEAD} && git ls-files -s
}
t merge.rebase exact '
    merge_clean && $G rebase side && merge_rebased'
t merge.rebase-onto exact '
    merge_clean && echo more >>g && git commit -qam more &&
    $G rebase --onto side root && merge_rebased'
t merge.rebase-ff exact '
    merge_history && git reset -q --hard root &&
    $G rebase side && $G rebase side && merge_rebased'
t merge.rebase-conflict exact '
    merge_history && $G rebase side; echo $?; git ls-files -u && cat f .git/{HEAD,ORIG_HEAD,REBASE_HEAD,MERGE_MSG} &&
    cat .git/rebase-merge/{head-name,orig-head,onto,done,git-rebase-todo,stopped-sha,author-script,msgnum,end,patch,message}'
t merge.rebase-abort exact '
    merge_history && ($G rebase side || test $? = 1) && $G rebase --abort && merge_rebased'
t merge.rebase-continue exact '
    merge_history && ($G rebase side || test $? = 1) && echo solved >f && git add f &&
    GIT_EDITOR=true $G rebase --continue && merge_rebased'
t merge.rebase-skip exact '
    merge_history && echo extra >g && git add g && git commit -qm extra &&
    ($G rebase side || test $? = 1) && $G rebase --skip && merge_rebased'
t merge.unborn exact '
    merge_history && git checkout -q --orphan fresh && git rm -q -rf . &&
    $G merge --ff-only side && merge_check'
t merge.redundant exact '
    merge_clean && $G merge --no-edit root side HEAD && merge_check'
t merge.config exact '
    merge_clean && git config branch.master.mergeoptions "--no-commit" &&
    $G merge side && cat .git/{MERGE_MSG,MERGE_HEAD} && git ls-files -s'
t merge.log exact '
    merge_clean && $G merge --no-edit --log side && merge_check'
t merge.nonmergeable exact '
    merge_history &&
    printf "%s\tnot-for-merge\tbranch x\n" "$(git rev-parse side)" >.git/FETCH_HEAD &&
    git checkout -q --orphan void && git rm -q -rf . && $G merge FETCH_HEAD'
t merge.file-cap exact '
    for n in {1..130}; do printf "old\na\nb\nc\nd\n"; done >b &&
    sed s/old/ours/ b >a && sed s/old/theirs/ b >c && $G merge-file -p a b c'
t merge.file-ztrim exact '
    printf "base\n" >b && printf "common\na\nend\n" >a &&
    printf "common\nc\nend\n" >c && $G merge-file -p --zdiff3 a b c'
t merge.file-crlf exact '
    printf "base\r\n" >b && printf "x\r\n" >a && printf "y\r\n" >c &&
    $G merge-file -p --diff3 a b c'
t merge.file-shared exact '
    git init -q && merge_inputs && git config merge.conflictStyle diff3 &&
    $G merge-file -p ours base theirs'
t merge.raw exact '
    merge_history && (git merge side >/dev/null || test $? = 1) &&
    $G diff --raw && $G diff-files && $G diff --cached --raw &&
    $G diff --stat && $G diff --numstat && $G diff --cached --stat'
t merge.ff-dirty exact '
    merge_history && git checkout -qb topic root && echo dirty >f &&
    $G merge side; echo $?; cat f .git/ORIG_HEAD && git ls-files -s'
t merge.ff-staged exact '
    merge_history && git checkout -qb topic root && echo extra >g && git add g &&
    $G merge side && merge_check'
t merge.ff-untracked exact '
    merge_series && git checkout -qb topic root && echo local >h &&
    $G merge side; echo $?; cat f h .git/ORIG_HEAD && git ls-files -s'
t merge.ff-only-orig exact '
    merge_history && $G merge --ff-only side; echo $?; cat .git/ORIG_HEAD'
t merge.pick-mainline exact '
    merge_clean && git merge -q -m join side && git branch joined &&
    git reset -q --hard HEAD^ && $G cherry-pick -m 1 joined && merge_check'
t merge.pick-multi-continue exact '
    merge_series && ($G cherry-pick -x side^ side || test $? = 1) &&
    echo solved >f && $G add f && GIT_EDITOR=true $G cherry-pick --continue &&
    git log -2 --format=raw && merge_check'
t merge.revert-abort exact '
    merge_history && ($G revert side || test $? = 1) &&
    $G revert --abort && merge_check'
t merge.revert-skip exact '
    merge_history && ($G revert side || test $? = 1) &&
    $G revert --skip && merge_check'
t merge.read-dirty exact '
    merge_history && echo danger >f && $G read-tree -mu root master side; echo $?; cat f && git ls-files -s'
t merge.read-dry exact '
    merge_history && $G read-tree -n -mu root master side && cat f && git ls-files -s'
t merge.base-all-sha256 exact '
    git init -q --object-format=sha256 && echo root >f && git add f &&
    git commit -qm start && git branch root && git commit -q --allow-empty -m next &&
    $G merge-base --all root HEAD && $G merge-base --is-ancestor root HEAD'
t merge.read-retry exact '
    merge_history && ($G read-tree -u root master side || test $? = 128) &&
    git ls-files -s && $G read-tree -mu root master side && $G ls-files -u'
