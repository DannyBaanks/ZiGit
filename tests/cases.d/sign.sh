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
