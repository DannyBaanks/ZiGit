# Oracle setup leaves the same three stages in both fixtures.
rr_start() {
    merge_history && git config rerere.enabled true &&
    test_must_conflict git merge side >/dev/null 2>&1
}
test_must_conflict() {
    "$@"
    test $? = 1
}
rr_dump() {
    if test -f .git/MERGE_RR; then od -An -tx1 .git/MERGE_RR; fi
    find .git/rr-cache -type f | sort | while read -r file; do echo "$file"; cat "$file"; done
    cat f && git ls-files -s
}
t merge2.record exact 'merge_history && git config rerere.enabled true &&
    test_must_conflict $G merge side && rr_dump'
t merge2.inspect exact 'rr_start && $G rerere status && $G rerere remaining &&
    $G rerere diff && echo fixed >f && $G rerere diff &&
    git add f && $G rerere remaining && $G rerere status'
t merge2.clear exact 'rr_start && $G rerere clear && rr_dump'
t merge2.expire exact 'rr_start && touch -d "16 days ago" .git/rr-cache/*/preimage &&
    $G rerere gc && rr_dump'
t merge2.resolve exact 'rr_start && echo fixed >f && $G rerere && rr_dump &&
    $G rerere status && $G rerere remaining'
t merge2.forget exact 'rr_start && echo fixed >f && git rerere && $G rerere forget f &&
    rr_dump && $G rerere status && $G rerere && rr_dump'
for flag in --rerere-autoupdate --no-rerere-autoupdate; do
    t "merge2.reuse$flag" exact 'rr_start && echo fixed >f && git rerere &&
        git reset -q --hard && test_must_conflict $G merge '"$flag"' side && rr_dump'
done
t merge2.autoupdate exact 'rr_start && echo fixed >f && git rerere &&
    git reset -q --hard && git config rerere.autoupdate true &&
    test_must_conflict $G merge side && rr_dump'
t merge2.continue exact 'rr_start && echo fixed >f && git add f &&
    GIT_EDITOR=true $G merge --continue && rr_dump && git log -1 --format=raw'
t merge2.abort exact 'rr_start && $G merge --abort && rr_dump'
t merge2.pick exact 'merge_history && git config rerere.enabled true &&
    test_must_conflict $G cherry-pick side && rr_dump && $G cherry-pick --abort && rr_dump'
t merge2.revert exact 'merge_history && git config rerere.enabled true &&
    test_must_conflict $G revert side && rr_dump'
t merge2.rebase exact 'merge_history && git config rerere.enabled true &&
    test_must_conflict $G rebase side && rr_dump && $G rebase --abort && rr_dump'
t merge2.am exact 'merge_history && git format-patch -1 side --stdout >box &&
    git config rerere.enabled true && $G am -3 box; echo $?; rr_dump; $G am --abort && rr_dump'
t merge2.commit exact 'rr_start && echo fixed >f && git add f &&
    $G commit -qm resolved && rr_dump && git log -1 --format=raw'
t merge2.commit-all exact 'rr_start && echo fixed >f &&
    $G commit -qam resolved && rr_dump && git log -1 --format=raw'
t merge2.sha256 exact 'export GIT_DEFAULT_HASH=sha256; merge_history &&
    git -c rerere.enabled=false merge side >/dev/null 2>&1; $G -c rerere.enabled=true rerere && rr_dump'
t merge2.diff3 exact 'merge_history && git -c merge.conflictStyle=diff3 merge side >/dev/null 2>&1;
    mkdir .git/rr-cache && $G rerere && rr_dump'
t merge2.reset exact 'rr_start && $G reset --hard && rr_dump'
t merge2.apply exact 'rr_start && echo fixed >f && git rerere &&
    git reset -q --hard && git diff root side >patch &&
    test_must_conflict $G apply --index -3 patch && rr_dump'
t merge2.pick-continue exact 'merge_history && git config rerere.enabled true &&
    test_must_conflict git cherry-pick side && echo fixed >f && git add f &&
    $G cherry-pick --continue && rr_dump'
t merge2.am-continue exact 'merge_history && git format-patch -1 side --stdout >box &&
    git config rerere.enabled true && git am -3 box; echo fixed >f; git add f;
    $G am --continue && rr_dump'
for args in 'root master side' 'master...side' 'root..master root..side' 'master^! side^-1' '--left-only master...side' '--right-only master...side' '--creation-factor=999 master...side' '--creation-factor 0 master...side' '--abbrev=10 --no-notes --no-dual-color root master master'; do
    t "merge2.range-${args// /_}" exact "merge_history && \$G range-diff $args"
done
rr_series() {
    git init -q && seq 20 >f && git add f && git commit -qm base &&
    git checkout -qb v1 && sed -i "5s/.*/first/" f && git commit -qam one &&
    sed -i "15s/.*/second/" f && git commit -qam two &&
    git checkout -qb v2 master && sed -i "5s/.*/first/" f && git commit -qam changed &&
    sed -i "15s/.*/other/" f && git commit -qam two
}
t merge2.range-changes exact 'rr_series && $G range-diff v1...v2'
t merge2.range-stat exact 'rr_series && $G range-diff --stat v1...v2'
t merge2.range-format exact 'merge_history && $G format-patch --stdout --range-diff=side -v2 root'
t merge2.range-cover exact 'rr_series && $G format-patch --stdout --cover-letter --range-diff=master..v1 master..v2'
t merge2.ours exact 'merge_history && $G merge -s ours side && merge_check'
t merge2.ours-ff exact 'merge_history && git reset -q --hard root &&
    $G merge --strategy=ours side && merge_check'
t merge2.resolve-strategy exact 'merge_clean && $G merge -s resolve side && merge_check'
t merge2.into exact 'merge_clean && $G merge --into-name=release side && merge_check'
rr_octopus() {
    merge_clean && git checkout -qb extra root && echo extra >h &&
    git add h && git commit -qm extra && git checkout -q master
}
t merge2.octopus exact 'rr_octopus && $G merge side extra && merge_check'
t merge2.octopus-ff exact 'rr_octopus && git reset -q --hard root &&
    $G merge -s octopus side extra && merge_check'
t merge2.octopus-reduce exact 'rr_octopus && $G merge root side extra side &&
    git log -1 --format=raw && git ls-files -s'
t merge2.helper-ours exact 'merge_history && $G merge-ours root -- HEAD side &&
    echo dirty >f && git add f && $G merge-ours root -- HEAD side'
rr_subtree() {
    merge_history && git reset -q --hard root && mkdir dir &&
    git mv f dir/f && git commit -qm structure
}
t merge2.subtree exact 'rr_subtree && $G merge -s subtree side &&
    git log -1 --format=raw && git ls-files -s && cat dir/f'
t merge2.subtree-path exact 'rr_subtree && $G merge -X subtree=dir side &&
    git log -1 --format=raw && git ls-files -s && cat dir/f'
