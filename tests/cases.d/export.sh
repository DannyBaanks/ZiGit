# Keep archive bytes intact until diff.sh compares them.
export_fixture='
git init -q &&
mkdir dir &&
echo hello >dir/a &&
echo skip >dir/hidden &&
echo "dir/hidden export-ignore" >.gitattributes &&
echo "version export-subst" >>.gitattributes &&
echo "\$Format:%H %an %s %h\$" >version &&
touch empty &&
printf "\0abc" >binary &&
echo abc >é && chmod +x é &&
ln -s dir/a sym &&
git add . && git commit -qm first &&
echo more >>dir/a && git commit -qam second &&
git branch side HEAD~ && git tag v1 HEAD~ &&
echo extra >untracked
'
t export.tar exact "$export_fixture"'$G archive HEAD'
t export.tar-tree exact "$export_fixture"'$G archive --mtime=@1112912053 HEAD^{tree}'
t export.tar-prefix exact "$export_fixture"'$G archive --prefix=outer/inner/ -v HEAD dir/a'
t export.tar-tag exact "$export_fixture"'$G archive v1'
t export.tar-add exact "$export_fixture"'
$G archive --prefix=one/ --add-file=untracked --add-virtual-file=x:y --prefix=two/ --add-file=dir/a --prefix= HEAD'
t export.tar-pax exact "$export_fixture"'$G archive --prefix="$(printf %0120d 1)" HEAD binary'
t export.tar-mask exact "$export_fixture"'$G -c tar.umask=0077 archive HEAD'
t export.tar-user exact "$export_fixture"'umask 027 && $G -c tar.umask=user archive HEAD'
t export.archive-ignore exact "$export_fixture"'echo "version export-ignore" >.gitattributes && $G archive --worktree-attributes HEAD'
t export.archive-committed-attrs exact "$export_fixture"'echo "version export-ignore" >.gitattributes && $G archive HEAD'
t export.archive-subdir exact "$export_fixture"'$G -C dir archive HEAD'
t export.archive-glob exact "$export_fixture"'$G archive HEAD -- ":(glob)**/a"'
t export.archive-exclude exact "$export_fixture"'$G archive HEAD -- ":!dir"'
t export.archive-remote exact "$export_fixture"'$G archive --remote=. HEAD'
t export.archive-remote-name exact "$export_fixture"'git remote add test . && $G archive --remote=test HEAD'
t export.tar-id exact "$export_fixture"'git archive HEAD | $G get-tar-commit-id'
t export.tar-no-id exact "$export_fixture"'git archive HEAD: | $G get-tar-commit-id'
t export.archive-list exact '$G archive -l'
t export.archive-missing exact "$export_fixture"'$G archive HEAD absent'
t export.archive-bad-rev exact "$export_fixture"'$G archive nowhere'
t export.archive-bad-format exact "$export_fixture"'$G archive --format=bad HEAD'
t export.archive-bad-file exact "$export_fixture"'$G archive --add-file=missing HEAD'
t export.archive-missing-colon exact "$export_fixture"'$G archive --add-virtual-file=bad HEAD'
t export.archive-file exact "$export_fixture"'$G archive -o out.tar HEAD && cat out.tar'
t export.zip-store exact "$export_fixture"'$G archive -0 --prefix=sub/ --format=zip HEAD'
t export.zip-infer exact "$export_fixture"'$G archive -o out.zip HEAD dir empty sym && cat out.zip'
t export.zip-deflate exact "$export_fixture"'
printf "%02000d" 1 >repeat && git add repeat && git commit -qm repeat &&
$G archive --format=zip HEAD repeat >a.zip && unzip -p a.zip repeat && unzip -lv a.zip | grep -o Defl:N'
t export.gzip-store exact "$export_fixture"'$G archive -0 --format=tgz HEAD'
t export.gzip exact "$export_fixture"'$G archive -9 -o out.tar.gz HEAD && gzip -dc out.tar.gz'
t export.tar-sha256 exact '
git init -q --object-format=sha256 && echo hi >a && git add a && git commit -qm hi && $G archive HEAD'

t export.bundle-all exact "$export_fixture"'
$G bundle create all --all && git bundle verify all && git clone -q --bare all copy && git -C copy fsck --strict'
t export.bundle-v3 exact "$export_fixture"'
$G bundle create --version=3 b HEAD && head -n4 b && git bundle verify b'
t export.bundle-range exact "$export_fixture"'
$G bundle create b HEAD~..master && head -n4 b && git bundle verify b'
t export.bundle-stdin exact "$export_fixture"'
echo master | $G bundle create - --stdin >b && git bundle list-heads b'
t export.bundle-limit exact "$export_fixture"'
$G bundle create b -1 HEAD && git bundle verify b'
t export.bundle-empty exact "$export_fixture"'$G bundle create b master..master'
t export.bundle-verify exact "$export_fixture"'git bundle create b --all && $G bundle verify b'
t export.bundle-verify-range exact "$export_fixture"'git bundle create b HEAD~..HEAD && $G bundle verify b'
t export.bundle-missing exact "$export_fixture"'
git bundle create b HEAD~..HEAD && git init -q --bare dest && $G -C dest bundle verify ../b'
t export.bundle-list exact "$export_fixture"'git bundle create b --all && $G bundle list-heads b refs/heads/master HEAD'
t export.bundle-invalid exact "$export_fixture"'echo garbage >b && $G bundle verify b'
t export.bundle-capability exact "$export_fixture"'printf "# v3 git bundle\n@bad=value\n\n" >b && $G bundle verify b'
t export.bundle-unbundle exact "$export_fixture"'
git bundle create b --all && git init -q dest &&
$G -C dest bundle unbundle ../b &&
git -C dest cat-file -p "$(git rev-parse HEAD)" &&
git verify-pack dest/.git/objects/pack/*.idx'
t export.bundle-thin exact "$export_fixture"'
git bundle create b HEAD~..HEAD && git init -q --bare dest &&
git bundle create base side && git -C dest bundle unbundle ../base &&
$G -C dest bundle unbundle ../b && git -C dest fsck --strict "$(git rev-parse HEAD)"'
t export.bundle-clone exact "$export_fixture"'
git bundle create b --all && $G clone -q --bare b dest &&
git -C dest show-ref --head && git -C dest fsck --strict'
t export.bundle-fetch exact "$export_fixture"'
git bundle create b --all && git init -q --bare dest &&
$G -C dest fetch -q ../b master:refs/heads/imported &&
git -C dest show-ref && git -C dest fsck --strict'
t export.bundle-ls-remote exact "$export_fixture"'git bundle create b --all && $G ls-remote b'
t export.bundle-sha256 exact '
git init -q --object-format=sha256 && echo hi >a && git add a && git commit -qm hi &&
$G bundle create b --all && head -n4 b && git bundle verify b'
t export.bundle-stdin-verify exact "$export_fixture"'git bundle create b HEAD && $G bundle verify - <b'

t export.fast-export exact "$export_fixture"'$G fast-export HEAD'
t export.fast-original exact "$export_fixture"'$G fast-export --show-original-ids HEAD'
t export.fast-range exact "$export_fixture"'$G fast-export HEAD~..master'
t export.fast-range-parents exact "$export_fixture"'$G fast-export --reference-excluded-parents HEAD~..HEAD'
t export.fast-full exact "$export_fixture"'$G fast-export --no-data --full-tree --use-done-feature HEAD'
t export.fast-marks exact "$export_fixture"'$G fast-export --export-marks=m HEAD && cat m && $G fast-export --import-marks=m HEAD'
t export.fast-tag exact "$export_fixture"'git tag -am message ann && $G fast-export --mark-tags HEAD ann'
t export.fast-all exact "$export_fixture"'$G fast-export --all'
t export.fast-progress exact "$export_fixture"'$G fast-export --progress=2 HEAD'
t export.fast-roundtrip exact "$export_fixture"'
git init -q --bare dest &&
$G fast-export --all | git -C dest fast-import --quiet &&
git -C dest show-ref && git -C dest fsck --strict'
t export.fast-import exact "$export_fixture"'
git tag -am message ann &&
git init -q --bare dest &&
git fast-export --all --show-original-ids --use-done-feature |
$G -C dest fast-import --quiet --export-marks=m &&
git -C dest show-ref && cat dest/m && git -C dest fsck --strict'
fast_input='
git init -q --bare dest &&
cat >stream <<EOF
feature done
option git quiet
blob
mark :1
data 3
abc
commit refs/heads/master
mark :2
committer A <a@example.com> 1112912053 -0700
data <<MSG
first
MSG
M 100644 :1 dir/a
M 755 inline run
data 2
hi

checkpoint
cat-blob :1
get-mark :2
ls :2 dir/a
ls :2 absent
reset refs/heads/side
from :2

commit refs/heads/master
committer B <b@example.com> 1112912054 -0700
data 3
two
from :2
C dir/a copy
R run go
D dir

progress imported
done
EOF
'
t export.fast-queries exact "$fast_input"'
$G -C dest fast-import --quiet --export-marks=m <stream &&
cat dest/m && git -C dest show-ref && git -C dest ls-tree -r HEAD && git -C dest fsck --strict'
t export.fast-import-marks exact "$fast_input"'
git -C dest fast-import --quiet --export-marks=m <stream &&
printf "reset refs/heads/other\nfrom :2\n\ndone\n" |
$G -C dest fast-import --quiet --import-marks=m &&
git -C dest show-ref'
t export.fast-rfc exact '
git init -q --bare dest &&
printf "commit refs/heads/master\ncommitter Name <n@example.com> Thu, 7 Apr 2005 15:27:00 -0700\ndata 1\nx\ndone\n" |
$G -C dest fast-import --quiet --date-format=rfc2822 &&
git -C dest cat-file commit master'
t export.fast-force exact "$export_fixture"'
git init -q --bare dest &&
git fast-export HEAD | git -C dest fast-import --quiet &&
printf "reset refs/heads/master\nfrom %s\ndone\n" "$(git rev-parse HEAD~)" |
$G -C dest fast-import --quiet --force && git -C dest show-ref'

t export.replace-create exact "$export_fixture"'$G replace HEAD HEAD~ && git replace -l --format=long'
t export.replace-list exact "$export_fixture"'git replace HEAD HEAD~ && $G replace -l --format=medium "*"'
t export.replace-delete exact "$export_fixture"'git replace HEAD HEAD~ && $G replace -d HEAD && git replace'
t export.replace-duplicate exact "$export_fixture"'git replace HEAD HEAD~ && $G replace HEAD HEAD~'
t export.replace-missing exact "$export_fixture"'$G replace -d HEAD'
t export.replace-type exact "$export_fixture"'$G replace HEAD HEAD:dir/a'
t export.replace-force exact "$export_fixture"'$G replace -f HEAD HEAD:dir/a && git cat-file -p HEAD'
t export.replace-graft exact "$export_fixture"'$G replace --graft HEAD && git cat-file -p HEAD'
t export.replace-convert exact "$export_fixture"'git rev-parse HEAD >.git/info/grafts && $G replace --convert-graft-file && test ! -f .git/info/grafts && git replace --format=long'
t export.replace-read exact "$export_fixture"'git replace HEAD HEAD~ && $G cat-file -p HEAD && GIT_NO_REPLACE_OBJECTS=1 $G cat-file -p HEAD'
t export.replace-packed exact "$export_fixture"'git replace HEAD HEAD~ && git pack-refs --all && $G log --format=%s && $G --no-replace-objects log --format=%s'
t export.replace-config exact "$export_fixture"'git replace HEAD HEAD~ && $G cat-file -p HEAD && $G -c core.useReplaceRefs=false cat-file -p HEAD'

t export.var-author exact '$G var GIT_AUTHOR_IDENT'
t export.var-committer exact 'git init -q && $G var GIT_COMMITTER_IDENT'
t export.var-list exact 'git init -q && GIT_EDITOR="emacs -nw" $G -c sequence.editor=vim var -l'
t export.var-branch exact '$G -c init.defaultBranch=foo var GIT_DEFAULT_BRANCH'
t export.var-system exact '$G var GIT_CONFIG_SYSTEM'
t export.var-unknown exact '$G var GIT_NOT_A_VAR'
t export.server-info exact "$export_fixture"'git tag -am hello tag && $G update-server-info && cat .git/info/refs .git/objects/info/packs'
t export.server-info-packed exact "$export_fixture"'git repack -adq && echo old >.git/info/refs && $G update-server-info --force && cat .git/info/refs .git/objects/info/packs'

export_graph='.git/objects/info/commit-graph'
t export.graph-reachable exact "$export_fixture"'$G commit-graph write --reachable && git commit-graph verify && cat '"$export_graph"
t export.graph-sha256 exact 'git init --object-format=sha256 -q && git commit --allow-empty -qm root &&
git commit --allow-empty -qm child && $G commit-graph write --reachable && cat '"$export_graph"
t export.graph-packed exact "$export_fixture"'git repack -adq && $G commit-graph write && cat '"$export_graph"
t export.graph-stdin-packs exact "$export_fixture"'git repack -adq && ls .git/objects/pack/*.idx | sed "s|.*/||" | $G commit-graph write --stdin-packs && cat '"$export_graph"
t export.graph-stdin-commits exact "$export_fixture"'git rev-parse HEAD~ | $G -c commitGraph.generationVersion=1 commit-graph write --stdin-commits && cat '"$export_graph"
t export.graph-append exact "$export_fixture"'git rev-parse HEAD~ | git commit-graph write --stdin-commits &&
git rev-parse HEAD | $G commit-graph write --append --stdin-commits && cat '"$export_graph"
t export.graph-octopus exact "$export_fixture"'a=$(git commit-tree -m left -p HEAD~ HEAD^{tree}) &&
b=$(git commit-tree -m right -p HEAD~ HEAD^{tree}) &&
git commit-tree -m octopus -p HEAD -p "$a" -p "$b" HEAD^{tree} | $G commit-graph write --stdin-commits && cat '"$export_graph"
t export.graph-overflow exact "$export_fixture"'GIT_COMMITTER_DATE="@4147483646 +0000" git commit --allow-empty -qm future &&
GIT_COMMITTER_DATE="@0 +0000" git commit --allow-empty -qm past && $G commit-graph write --reachable && cat '"$export_graph"
t export.graph-zero exact 'git init -q && GIT_COMMITTER_DATE="@0 +0000" git commit --allow-empty -qm zero &&
$G commit-graph write --reachable && cat '"$export_graph"
t export.graph-verify exact "$export_fixture"'git commit-graph write --reachable && $G commit-graph verify'
t export.graph-small exact "$export_fixture"'echo bad >.git/objects/info/commit-graph && $G commit-graph verify'
t export.graph-bad-input exact "$export_fixture"'echo HEAD | $G commit-graph write --stdin-commits'
t export.graph-checksum exact "$export_fixture"'git commit-graph write --reachable && chmod u+w .git/objects/info/commit-graph &&
printf x >>.git/objects/info/commit-graph && $G commit-graph verify'

t export.gzip-store-blocks exact "$export_fixture"'
head -c 70000 /dev/zero >large && $G archive --format=tgz -0 --add-file=large HEAD'
t export.gzip-stream exact "$export_fixture"'
head -c 500000 /dev/zero >large && $G archive --format=tgz -1 --add-file=large HEAD >stream && gzip -dc stream'
t export.fast-rfc-day exact '
git init -q --bare dest &&
printf "commit refs/heads/master\ncommitter Name <n@example.com> 7 Apr 2005 15:27:00 -0700\ndata 1\nx\ndone\n" |
$G -C dest fast-import --quiet --date-format=rfc2822 &&
git -C dest cat-file commit master'
t export.zip-local exact "$export_fixture"'TZ=America/Mexico_City $G archive --format=zip -0 HEAD'
t export.fast-now exact '
git init -q --bare dest &&
printf "commit refs/heads/master\ncommitter Name <n@example.com> now\ndata 1\nx\ndone\n" |
TZ=America/Mexico_City $G -C dest fast-import --quiet --date-format=now &&
git -C dest cat-file commit master | sed -E "s/> [0-9]+ /> time /"'
