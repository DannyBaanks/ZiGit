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
