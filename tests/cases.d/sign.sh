t sign-commit-fail exact '
git init -q && git commit --allow-empty -qm base &&
git config gpg.program false &&
$G commit --allow-empty -S -m rejected
'
t sign-tag-fail exact '
git init -q && git commit --allow-empty -qm base &&
git config gpg.program false &&
$G tag -u fake -m rejected bad
'
if command -v ssh-keygen >/dev/null; then
t sign-ssh-create exact '
test -f "$ROOT/signkey" || ssh-keygen -q -t ed25519 -N "" -f "$ROOT/signkey"
git init -q &&
git config gpg.format ssh &&
git config user.signingKey "$ROOT/signkey" &&
git config gpg.ssh.allowedSignersFile allowed &&
echo "user $(cat "$ROOT/signkey.pub")" >allowed &&
$G commit -q --allow-empty -S -m initial &&
$G tag -sm release v1 &&
git verify-commit HEAD && git verify-tag v1
'
fi
if command -v ssh-keygen >/dev/null; then
t sign-ssh-verify exact '
test -f "$ROOT/signkey" || ssh-keygen -q -t ed25519 -N "" -f "$ROOT/signkey"
git init -q &&
git config gpg.format ssh &&
git config user.signingKey "$ROOT/signkey" &&
git config gpg.ssh.allowedSignersFile allowed &&
echo "user $(cat "$ROOT/signkey.pub")" >allowed &&
git commit -q --allow-empty -S -m initial &&
git tag -sm release v1 &&
$G verify-commit -v HEAD &&
$G verify-tag --raw v1 &&
$G log --show-signature --format="%G?|%GS|%GK|%GF|%GP|%GT|%GG"
'
fi
t sign-unsigned exact '
git init -q && git commit --allow-empty -qm base &&
git tag -am msg unsigned &&
$G log --format="%G?|%GS|%GK|%GF|%GP|%GT|%GG" &&
$G verify-tag unsigned; $G verify-commit HEAD
'
t sign-mailmap exact '
git init -q &&
echo one >f && git add f && git commit -qm one &&
echo "Author <real@example.com> <AUTHOR@example.com>" >.mailmap &&
echo "Tester <committer@example.com>" >>.mailmap &&
$G check-mailmap "A <author@example.com>" &&
$G log --no-mailmap --format="%an %aN %ae %aE %cN %cE" &&
$G log --use-mailmap --author=Author &&
$G shortlog -se HEAD &&
$G blame --porcelain f
'
t sign-mailmap-sources exact '
git init -q &&
echo "Generic <author@example.com>" >.mailmap &&
echo "Exact <match> A U Thor <author@example.com>" >map &&
git add map && git commit -qm one &&
git config mailmap.blob HEAD:map &&
echo "File Name <author@example.com>" >extra &&
git config mailmap.file extra &&
printf "%s\n" "Another <author@example.com>" | $G check-mailmap --stdin "a u thor <author@example.com>" &&
$G log --format="%aN <%aE>"
'
t sign-mailmap-empty exact '
git init -q &&
printf "%s\n" "A <a> <>" "B <> <b>" >.mailmap &&
$G check-mailmap "Empty <>" "Bee <b>"
'
t sign-mailmap-lookup exact '
git init -q && git commit --allow-empty -qm base &&
echo "Mapped <mapped> <author@example.com>" >.mailmap &&
$G commit --author=Mapped --allow-empty -qm next &&
git log -1 --format="%an <%ae>"
'
t sign-hook-run exact '
git init -q && mkdir hooks && git config core.hooksPath hooks &&
printf "#!/bin/sh\necho \"\$1\"\ncat\nexit 7\n" >hooks/example &&
chmod +x hooks/example && echo stdin >input &&
$G hook run --ignore-missing absent && $G hook run --to-stdin=input example -- "a b"
'
t sign-hook-abort exact '
git init -q && echo base >f && git add f && git commit -qm first &&
cp .git/index before && echo change >f &&
printf "#!/bin/sh\necho blocked >&2\nexit 1\n" >.git/hooks/pre-commit &&
chmod +x .git/hooks/pre-commit &&
$G commit -qam rejected; echo $?; cmp before .git/index && git log -1 --format=%s
'
t sign-hook-message exact '
git init -q &&
printf "#!/bin/sh\necho \"\$2\" >>\"\$1\"\n" >.git/hooks/prepare-commit-msg &&
printf "#!/bin/sh\necho verified >>\"\$1\"\n" >.git/hooks/commit-msg &&
printf "#!/bin/sh\necho post\n" >.git/hooks/post-commit &&
chmod +x .git/hooks/{prepare-commit-msg,commit-msg,post-commit} &&
$G commit -qm first --allow-empty && $G commit -nqm second --allow-empty && git log --format=%B
'
t sign-hook-checkout exact '
git init -q && git commit --allow-empty -qm first && git branch side &&
printf "#!/bin/sh\necho \"\$@\"\n" >.git/hooks/post-checkout &&
chmod +x .git/hooks/post-checkout && $G checkout -q side
'
t sign-transaction exact '
git init -q && git commit --allow-empty -qm one &&
printf "#!/bin/sh\necho \"\$1\"\ncat\n" >.git/hooks/reference-transaction &&
chmod +x .git/hooks/reference-transaction &&
$G update-ref refs/heads/side HEAD
'
t sign-pre-push exact '
git init -q && git commit --allow-empty -qm one && git init -q --bare dest &&
printf "#!/bin/sh\necho \"\$@\"\ncat\nexit 1\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push && $G push dest HEAD
'
t sign-receive exact '
git init -q && git commit --allow-empty -qm one && git init -q --bare dest &&
for h in pre-receive update post-receive post-update; do
printf "#!/bin/sh\necho $h \"\$@\" >>ran\ncat >>ran\n" >dest/hooks/$h && chmod +x dest/hooks/$h
done &&
$G push -q dest HEAD && cat dest/ran
'
t sign-column exact '
printf "%s\n" one two three four five six seven eight nine ten eleven |
$G column --width=20 --mode=row,dense
'
t sign-request-pull exact '
git init -q && echo one >f && git add f && git commit -qm base &&
echo two >>f && git commit -qam second && git tag -am note release &&
$G request-pull HEAD~ . release
'
t sign-difftool exact '
git init -q && echo old >f && git add f && git commit -qm base &&
echo new >f && git config diff.tool custom &&
git config difftool.custom.cmd "cat \"\$LOCAL\" \"\$REMOTE\"" &&
$G difftool --no-prompt &&
git config difftool.custom.cmd "cat \"\$LOCAL/f\" \"\$REMOTE/f\"" &&
$G difftool --dir-diff
'
t sign-mergetool exact '
git init -q && echo old >f && git add f && git commit -qm base &&
git checkout -qb side && echo side >f && git commit -qam side &&
git checkout -q master && echo main >f && git commit -qam main &&
! git merge side >/dev/null &&
git config merge.tool custom &&
git config mergetool.custom.cmd "cat \"\$REMOTE\" >\"\$MERGED\"" &&
git config mergetool.custom.trustExitCode true &&
$G mergetool -y && cat f && git show :f
'
t sign-merge-index exact '
git init -q && seq 10 >f && git add f && git commit -qm base &&
git checkout -qb side && sed -i "s/^1$/one/" f && git commit -qam side &&
git checkout -q master && sed -i "s/^9$/nine/" f && git commit -qam main &&
git read-tree -i -m HEAD~ HEAD side &&
$G merge-index git-merge-one-file -a && cat f && git show :f
'
t sign-difftool-copy exact '
git init -q && echo old >f && git add f && git commit -qm base &&
echo new >f &&
printf "#!/bin/sh\necho changed >\"\$2/f\"\n" >"my tool" && chmod +x "my tool" &&
$G difftool -d --no-symlinks --extcmd "$PWD/my tool" HEAD && cat f
'
t sign-difftool-trust exact '
git init -q && echo old >f && git add f && git commit -qm base &&
echo new >f && git config difftool.test.cmd false &&
$G difftool -y --tool=test --trust-exit-code
'
t sign-hook-checkout-file exact '
git init -q && echo old >f && git add f && git commit -qm first &&
printf "#!/bin/sh\necho \"\$@\"\n" >.git/hooks/post-checkout &&
chmod +x .git/hooks/post-checkout && echo changed >f && $G checkout -q -- f
'
t sign-hook-worktree exact '
git init -q && git commit --allow-empty -qm first &&
printf "#!/bin/sh\necho \"\$@\"\n" >.git/hooks/post-checkout &&
chmod +x .git/hooks/post-checkout && $G worktree add -q --detach child HEAD
'
t sign-hook-clone exact '
git init -q source && git -C source commit --allow-empty -qm first &&
mkdir hooks && printf "#!/bin/sh\necho \"\$@\"\n" >hooks/post-checkout &&
chmod +x hooks/post-checkout &&
$G -c core.hooksPath="$PWD/hooks" clone -q source dest && rm -rf dest
'
if command -v ssh-keygen >/dev/null; then
t sign-ssh-merge exact '
test -f "$ROOT/signkey" || ssh-keygen -q -t ed25519 -N "" -f "$ROOT/signkey"
git init -q && git config gpg.format ssh && git config user.signingKey "$ROOT/signkey" &&
git config gpg.ssh.allowedSignersFile allowed &&
echo "user $(cat "$ROOT/signkey.pub")" >allowed &&
git commit -qm base --allow-empty && git checkout -qb side &&
echo side >s && git add s && git commit -qm side &&
git checkout -q master && echo main >m && git add m && git commit -qm main &&
$G merge -q -S -m merged side && git verify-commit HEAD
'
t sign-ssh-config exact '
test -f "$ROOT/signkey" || ssh-keygen -q -t ed25519 -N "" -f "$ROOT/signkey"
git init -q && git config gpg.format ssh && git config user.signingKey "$ROOT/signkey" &&
git config commit.gpgSign true && git config tag.gpgSign true &&
$G commit -q --allow-empty -m via-config && $G tag -m release v1 &&
$G commit -q --allow-empty --no-gpg-sign -m unsigned &&
git cat-file commit HEAD && git cat-file tag v1
'
fi
