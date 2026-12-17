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
