# Git supplies only the fixtures and independent inspection.
sub_source='
# The harness normalizes sandbox paths in output only. Normalize the same
# prefix in local clone URLs and HEAD reflogs before its disk snapshot.
sub_paths() {
    find "$sandbox" -type f \( -name config -o -name HEAD \) -exec sed -i "s#$sandbox#<DIR>#g" {} +
}
sandbox=$PWD
trap sub_paths EXIT
git init -q u && echo first >u/f && git -C u add f && git -C u commit -qm first &&
git init -q p && cd p
'
sub_fixture="$sub_source"'
git -c protocol.file.allow=always submodule add -q --name lib ../u d/x &&
git commit -qm link
'
sub_empty="$sub_fixture"'
git submodule deinit -q --all
'
t sub-status exact "$sub_fixture"'
$G submodule && git -C d/x commit --allow-empty -qm second &&
$G submodule status && $G submodule --cached
'
t sub-init exact "$sub_empty"'
git config -f .gitmodules submodule.lib.update merge &&
$G submodule && $G submodule init && $G submodule init && $G submodule
'
t sub-active exact "$sub_empty"'
git config submodule.active ":(exclude)d/x" &&
$G submodule init && $G submodule init d/x
'
t sub-foreach exact "$sub_fixture"'
$G submodule foreach "echo \$name \$sm_path \$path \$displaypath \$sha1 \$toplevel" &&
$G submodule -q foreach echo two words
'
t sub-foreach-stop exact "$sub_fixture"'
$G submodule foreach false
'
t sub-branch exact "$sub_fixture"'
$G submodule set-branch -b topic d/x && cat .gitmodules &&
$G submodule set-branch --default d/x && cat .gitmodules
'
t sub-sync exact "$sub_fixture"'
$G submodule set-url d/x ../other && cat .gitmodules &&
git config -f .gitmodules submodule.lib.url ../u && $G submodule sync
'
t sub-bad-name exact "$sub_empty"'
git config -f .gitmodules --rename-section submodule.lib submodule.../evil &&
$G submodule init
'
t sub-dash-url exact "$sub_empty"'
git config -f .gitmodules submodule.lib.url -oops && $G submodule init
'
t sub-dash-path exact "$sub_empty"'
git config -f .gitmodules submodule.lib.path -oops && $G submodule status
'
t sub-command exact "$sub_empty"'
git config -f .gitmodules submodule.lib.update "!touch unsafe" && $G submodule init
'
t sub-unmatched exact "$sub_fixture"'
$G submodule status missing
'
t sub-deny exact "$sub_source"'
$G submodule add ../u x
'
t sub-name exact "$sub_source"'
$G submodule add --name a/../b ../u x
'
t sub-add-embedded exact "$sub_source"'
mv ../u src && $G submodule add ./src && cat .gitmodules && git ls-files --stage
'
t sub-absorb exact "$sub_source"'
mv ../u src && git submodule add -q --name a/b ./src &&
$G submodule absorbgitdirs && cat src/.git && git -C src rev-parse HEAD &&
$G submodule absorbgitdirs
'
t sub-add exact "$sub_source"'
$G -c protocol.file.allow=always submodule add --name a/b -b master ../u dir/sub &&
cat .gitmodules dir/sub/.git && git ls-files --stage &&
git -C dir/sub config --local -l && git -C dir/sub show-ref --head &&
git -C dir/sub fsck && git -C dir/sub status --porcelain &&
rm -rf .git/modules
'
t sub-deinit exact "$sub_fixture"'
$G submodule deinit d/x && test -d d/x && test ! -e d/x/.git
'
t sub-dirty exact "$sub_fixture"'
echo edit >>d/x/f && $G submodule deinit --all
'
t sub-local-policy exact "$sub_source"'
git config protocol.file.allow always && $G submodule add ../u x
'
t sub-update-init exact "$sub_empty"'
$G submodule update --init && cat d/x/.git d/x/f &&
git -C d/x status -sb && git -C d/x rev-parse HEAD && $G submodule status
'
t sub-update-force exact "$sub_fixture"'
echo changed >>d/x/f && $G submodule update --force && cat d/x/f && git -C d/x status -sb
'
t sub-update-checkout exact "$sub_fixture"'
git -C d/x commit -qm next --allow-empty && $G submodule update && git -C d/x status -sb
'
t sub-update-none exact "$sub_fixture"'
git config submodule.lib.update none && $G submodule update
'
t sub-update-remote exact "$sub_fixture"'
git -C d/x update-ref refs/remotes/origin/topic "$(echo topic | git -C d/x commit-tree HEAD: -p HEAD)" &&
git config -f .gitmodules submodule.lib.branch topic &&
$G submodule update --remote --no-fetch && git -C d/x log -1 --oneline
'
t sub-add-update exact "$sub_source"'
git -c protocol.file.allow=always submodule add -q ../u x && git commit -qm x &&
cd .. && git clone -q p copy && cd copy &&
$G -c protocol.file.allow=always submodule update --init &&
cat x/.git x/f &&
git -C x fsck && git -C x status -sb && git -C x config -l --local &&
rm -rf .git/modules
'
t sub-clone exact "$sub_fixture"'
cd .. && $G -c protocol.file.allow=always clone -q --recurse-submodules p copy &&
git -C copy config --get-all submodule.active && git -C copy submodule status &&
cat copy/d/x/.git copy/d/x/f && git -C copy/d/x fsck && rm -rf copy
'
t sub-remote-dot exact "$sub_source"'
git commit --allow-empty -qm base && $G clone -q . second &&
git -C second config remote.origin.url && rm -rf second
'
t sub-summary exact "$sub_fixture"'
git -C d/x commit -qm second --allow-empty && git -C d/x commit -qm third --allow-empty &&
$G submodule summary -n 1 && git add d/x && $G submodule summary --cached &&
git -C d/x checkout -q HEAD~2 && $G submodule summary --files
'
t sub-summary-add exact "$sub_source"'
mv ../u src && git add src 2>/dev/null && $G submodule summary
'
t sub-status-dirty exact "$sub_fixture"'
echo dirt >>d/x/f && touch d/x/new &&
$G status && $G status -s && $G status --porcelain=v2 && $G status --ignore-submodules=dirty
'
t sub-status-untracked exact "$sub_fixture"'
touch d/x/new && $G status --short && $G status --porcelain && $G status --porcelain=v2 &&
$G status --ignore-submodules=untracked
'
t sub-status-summary exact "$sub_fixture"'
git -C d/x commit -qm second --allow-empty && $G -c status.submoduleSummary=true status &&
git add d/x && $G -c status.submoduleSummary=1 status
'
t sub-diff-dirty exact "$sub_fixture"'
echo dirt >>d/x/f && touch d/x/new &&
$G diff && $G diff --submodule=log && $G diff --ignore-submodules=dirty
'
t sub-diff-log exact "$sub_fixture"'
git -C d/x commit -qm second --allow-empty && $G diff --submodule &&
git add d/x && $G -c diff.submodule=log diff --cached && $G diff --cached --ignore-submodules=all
'
t sub-diff-inline exact "$sub_fixture"'
echo next >>d/x/f && git -C d/x commit -qam second &&
$G diff --submodule=diff && echo dirty >>d/x/f && $G diff --submodule=diff
'
t sub-embedded exact "$sub_source"'
mv ../u child && $G add child && git ls-files --stage
'
t sub-embedded-quiet exact "$sub_source"'
mv ../u child && $G add --no-warn-embedded-repo child && git ls-files --stage
'
t sub-list exact "$sub_fixture"'
$G ls-files --recurse-submodules --stage && $G ls-files --recurse-submodules -z &&
git config submodule.lib.active false && $G ls-files --recurse-submodules
'
t sub-combined exact "$sub_fixture"'
a=$(git rev-parse HEAD) &&
b=$(git -C d/x rev-parse HEAD:f) &&
printf "0 %040d\td/x\n160000 %s 2\td/x\n160000 %s 3\td/x\n" 0 "$a" "$b" | git update-index --index-info &&
$G diff
'
sub_fetch="$sub_fixture"'
cd .. && git -c protocol.file.allow=always clone -q --recurse-submodules p copy &&
git -C u commit --allow-empty -qm newer && cd copy
'
t sub-fetch exact "$sub_fetch"'
$G fetch --recurse-submodules &&
git -C d/x rev-parse origin/master && git -C d/x fsck &&
rm -rf .git/modules
'
t sub-fetch-config exact "$sub_fetch"'
git config fetch.recurseSubmodules true &&
$G fetch -q && git -C d/x rev-parse origin/master && rm -rf .git/modules
'
t sub-fetch-demand exact "$sub_fetch"'
git -C ../p/d/x fetch -q && git -C ../p/d/x checkout -q origin/master &&
git -C ../p add d/x && git -C ../p commit -qm next &&
$G fetch --recurse-submodules=on-demand &&
git -C d/x rev-parse origin/master && git rev-parse origin/master &&
git fsck && git -C d/x fsck && cd .. && rm -rf copy
'
sub_versions="$sub_fixture"'
git branch old && echo second >d/x/f && git -C d/x commit -qam second &&
git add d/x && git commit -qm second
'
for sub_move in checkout switch reset read-tree; do
    case $sub_move in
        checkout) sub_args="checkout -q --recurse-submodules old" ;;
        switch) sub_args="-c submodule.recurse=true switch -q old" ;;
        reset) sub_args="reset --recurse-submodules --hard old" ;;
        read-tree) sub_args="read-tree --reset -u --recurse-submodules old" ;;
    esac
    t "sub-recurse-$sub_move" exact "$sub_versions"'
    $G '"$sub_args"' && git -C d/x status -sb && git -C d/x rev-parse HEAD && cat d/x/f
    '
done
t sub-missing-modules exact "$sub_fixture"'
rm .gitmodules && $G submodule status
'
t sub-move exact "$sub_fixture"'
$G mv -v d/x moved && cat moved/.git .gitmodules && git -C moved status -sb && git ls-files --stage
'
t sub-rm exact "$sub_fixture"'
$G rm d/x && cat .gitmodules && git ls-files --stage && test ! -d d/x
'
t sub-rm-cached exact "$sub_fixture"'
$G rm --cached d/x && cat .gitmodules && git ls-files --stage && git -C d/x status --short
'
t sub-rm-dirty exact "$sub_fixture"'
touch d/x/untracked && $G rm d/x
'
t sub-update-continue exact "$sub_versions"'
git -c protocol.file.allow=always submodule add -q ../u other &&
git -C other commit --allow-empty -qm extra && git update-index --cacheinfo 160000,$(git rev-parse old:d/x),d/x &&
echo dirty >>d/x/f &&
$G submodule update; echo $?; git -C other rev-parse HEAD; cat d/x/f
'
for sub_method in merge rebase; do
    t "sub-update-$sub_method" exact "$sub_versions"'
    git -C d/x branch tip && git -C d/x reset --hard -q HEAD^ &&
    $G submodule update -q --'"$sub_method"' && git -C d/x status -sb && cat d/x/f
    '
done
t sub-nested exact "$sub_fixture"'
git -c protocol.file.allow=always -C d/x submodule add -q ../u inner &&
git -C d/x commit -qm nested && $G submodule foreach --recursive "echo \$sm_path \$displaypath" &&
$G ls-files --recurse-submodules
'
t sub-grep exact "$sub_fixture"'
echo staged >d/x/f && git -C d/x add f && echo working >d/x/f &&
$G grep --recurse-submodules -n working &&
$G grep --cached --recurse-submodules staged &&
$G grep --recurse-submodules first HEAD &&
$G -c submodule.recurse=true grep working -- d &&
git config submodule.lib.active false && $G grep --recurse-submodules working
'
t sub-grep-nested exact "$sub_fixture"'
git -c protocol.file.allow=always -C d/x submodule add -q ../u inner &&
$G grep --recurse-submodules first &&
$G grep --recurse-submodules --cached first -- d/x/inner
'
t sub-worktree exact "$sub_fixture"'
$G worktree add -q --detach ../linked HEAD && test -d ../linked/d/x && test ! -f ../linked/d/x/.git &&
$G -C ../linked -c protocol.file.allow=always submodule update -q --init &&
cat ../linked/d/x/.git && git -C ../linked/d/x config core.worktree &&
git -C ../linked/d/x fsck && git -C ../linked/d/x status -sb &&
git -C d/x status -sb && rm -rf .git/worktrees/linked/modules
'
t sub-grep-untracked exact "$sub_fixture"'
$G grep --recurse-submodules --untracked first
'
t sub-grep-order exact "$sub_fixture"'
echo first >d/x.txt && git add d/x.txt && $G grep --cached --recurse-submodules first
'
# Both receive repositories are disposable fixtures in this sandbox.
sub_push="$sub_fixture"'
git clone -q --bare ../u ../child.git && git clone -q --bare . ../parent.git &&
git -C d/x remote set-url origin "$sandbox/child.git" &&
git remote add origin "$sandbox/parent.git" &&
git -C d/x commit --allow-empty -qm second && git add d/x && git commit -qm second
'
t sub-push-check exact "$sub_push"'
$G push --recurse-submodules=check origin master; echo $? &&
git -C ../parent.git rev-parse master && git -C ../child.git rev-parse master
'
t sub-push-demand exact "$sub_push"'
$G push --recurse-submodules=on-demand origin master &&
git -C ../child.git rev-parse master && git -C ../parent.git rev-parse master &&
git -C d/x rev-parse origin/master && git rev-parse origin/master &&
git -C ../child.git fsck && git -C ../parent.git fsck &&
git -C ../child.git rev-list --objects --all && git -C ../parent.git rev-list --objects --all &&
rm -rf ../child.git/objects ../parent.git/objects
'
t sub-push-ready exact "$sub_push"'
git -C d/x push -q origin master &&
$G push --recurse-submodules=check origin master &&
git -C ../parent.git rev-parse master && git -C ../parent.git fsck &&
git -C ../parent.git rev-list --objects --all && rm -rf ../parent.git/objects
'
t sub-push-intermediate exact "$sub_push"'
git -C d/x checkout -q HEAD^ && git add d/x && git commit -qm back &&
$G push --recurse-submodules=check origin master
'
t sub-push-config exact "$sub_push"'
$G -c push.recurseSubmodules=on-demand push -q origin master &&
git -C ../child.git rev-parse master && git -C ../parent.git rev-parse master &&
git -C ../child.git fsck && git -C ../parent.git fsck &&
rm -rf ../child.git/objects ../parent.git/objects
'
t sub-push-unpublished exact "$sub_push"'
git -C d/x branch extra && git -C d/x checkout -q extra && git -C d/x branch -f master HEAD^ &&
$G push --recurse-submodules=on-demand origin master; echo $? &&
git -C ../parent.git rev-parse master && git -C ../child.git rev-parse master
'
