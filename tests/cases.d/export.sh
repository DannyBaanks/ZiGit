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
