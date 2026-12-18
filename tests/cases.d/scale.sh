t scale.gitlink exit '
git init -q &&
git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,deps/lib &&
git commit -qm link &&
$G read-tree --reset -u HEAD &&
test -d deps/lib && test ! -e deps/lib/.git &&
$G add deps/lib &&
$G ls-files -s &&
$G status --porcelain=v2 &&
git update-index --cacheinfo 160000,2222222222222222222222222222222222222222,deps/lib &&
$G diff --cached &&
$G commit -qm change &&
$G fsck --strict &&
git ls-tree -r HEAD
'

t scale.unrelated-corruption exact '
git init -q &&
a=$(echo first | git hash-object -w --stdin) &&
b=$(echo second | git hash-object -w --stdin) &&
printf "%s\n" "$a" "$b" | git pack-objects --window=0 .git/objects/pack/pack &&
git prune-packed &&
pack=$(echo .git/objects/pack/*.pack) &&
chmod u+w "$pack" &&
printf X | dd of="$pack" bs=1 seek=13 conv=notrunc status=none &&
$G cat-file -p "$b"
'

t scale.big-file exact '
git init -q &&
git config core.bigFileThreshold 1k &&
for i in a b c; do printf "%04096d%s" 0 "$i" | git hash-object -w --stdin; done >ids &&
$G pack-objects --stdout <ids >p.pack &&
git index-pack p.pack >/dev/null &&
git verify-pack -v p.idx | grep "^non delta:"
'

t scale.log-width exact '
git init -q &&
git commit -qm first --allow-empty &&
python3 -c "for i in range(17000): print(f\"blob\\ndata 5\\n{i:05}\")" | git fast-import --quiet &&
$G log -1 --oneline &&
$G log --abbrev=7 -1 --oneline
'

t scale.gitlink-update exact '
git init -q &&
git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub &&
git commit -qm initial &&
git init -q sub && git -C sub commit --allow-empty -qm next &&
$G status --porcelain=v2 && $G diff &&
$G add sub && $G status --porcelain=v2 &&
$G diff --cached && $G ls-files -s &&
$G commit -qm update && $G fsck --strict
'

t scale.big-packed exact '
git init -q &&
git config core.bigFileThreshold 1k &&
git config core.deltaBaseCacheLimit 0 &&
for i in a b c; do printf "%0131072d%s" 0 "$i" | git hash-object -w --stdin; done >ids &&
git pack-objects --window=0 .git/objects/pack/pack <ids &&
git prune-packed &&
$G pack-objects --stdout <ids >p.pack &&
git index-pack p.pack >/dev/null &&
git verify-pack -v p.idx | grep "^non delta:" &&
git init -q fresh && cd fresh &&
git config core.bigFileThreshold 1k &&
$G unpack-objects -q <../p.pack &&
while read id; do git cat-file blob "$id" | git hash-object --stdin; done <../ids
'

t scale.bitmap-write exact '
git init -q &&
for i in 1 2 3 4 5; do
  echo "file $i" > "f$i.txt" && git add . && git commit -qm "c$i"
done &&
git checkout -qb feat HEAD~2 &&
echo "branch" > b.txt && git add . && git commit -qm b1 &&
git tag -a v1 -m "tag v1" HEAD &&
$G repack -adb -q &&
test -n "$(ls .git/objects/pack/*.bitmap 2>/dev/null)" &&
git fsck --full --strict &&
git rev-list --test-bitmap HEAD >/dev/null 2>&1 &&
$G rev-list --use-bitmap-index --count --all &&
$G rev-list --use-bitmap-index --count --objects --all &&
$G rev-list --use-bitmap-index --count master..feat &&
git rev-list --use-bitmap-index --count --objects --all &&
mv .git/objects/pack packs
'

t scale.bitmap-config exact '
git init -q &&
for i in 1 2 3; do
  echo "x$i" > "x$i.txt" && git add . && git commit -qm "c$i"
done &&
git config pack.writeBitmaps true &&
$G repack -ad -q &&
test -n "$(ls .git/objects/pack/*.bitmap 2>/dev/null)" &&
git rev-list --test-bitmap HEAD >/dev/null 2>&1 &&
$G rev-list --use-bitmap-index --count --objects --all &&
mv .git/objects/pack packs
'

t scale.bitmap-read-git exact '
git init -q &&
for i in 1 2 3 4 5; do
  echo "g$i" > "g$i.txt" && git add . && git commit -qm "c$i"
done &&
git checkout -qb side HEAD~2 &&
echo "side" > s.txt && git add . && git commit -qm s1 &&
git repack -adb -q &&
$G rev-list --use-bitmap-index --count --all &&
$G rev-list --use-bitmap-index --count --objects --all &&
$G rev-list --use-bitmap-index --count master..side &&
$G rev-list --use-bitmap-index --objects --all | sort
'

t scale.bitmap-sha256 exact '
git init --object-format=sha256 -q &&
for i in 1 2 3; do
  echo "s$i" > "s$i.txt" && git add . && git commit -qm "c$i"
done &&
$G repack -adb -q &&
test -n "$(ls .git/objects/pack/*.bitmap 2>/dev/null)" &&
git fsck --full --strict &&
$G rev-list --use-bitmap-index --count --all &&
$G rev-list --use-bitmap-index --count --objects --all &&
mv .git/objects/pack packs
'

t scale.cruft-gc exact '
git init -q &&
echo live > live.txt && git add . && git commit -qm live &&
fresh=$(echo fresh-orphan | git hash-object -w --stdin) &&
old=$(echo old-orphan | git hash-object -w --stdin) &&
touch -d "2020-01-01 00:00:00 UTC" ".git/objects/$(echo "$old" | cut -c1-2)/$(echo "$old" | cut -c3-)" &&
$G gc --cruft --prune=2.weeks.ago -q &&
test -n "$(ls .git/objects/pack/*.mtimes 2>/dev/null)" &&
git fsck --full --strict &&
git cat-file -p "$fresh" &&
! git cat-file -e "$old" 2>/dev/null &&
git count-objects -v | grep -E "^(count|in-pack|packs|garbage):" &&
mv .git/objects/pack packs && mv .git/objects/info info
'

t scale.cruft-repack-expire exact '
git init -q &&
echo live > live.txt && git add . && git commit -qm live &&
fresh=$(echo fresh-cruft | git hash-object -w --stdin) &&
old=$(echo old-cruft | git hash-object -w --stdin) &&
touch -d "2020-01-01 00:00:00 UTC" ".git/objects/$(echo "$old" | cut -c1-2)/$(echo "$old" | cut -c3-)" &&
$G repack --cruft -d -q &&
test -n "$(ls .git/objects/pack/*.mtimes 2>/dev/null)" &&
git cat-file -p "$fresh" &&
git cat-file -p "$old" &&
$G repack --cruft -d --cruft-expiration=2.weeks.ago -q &&
test -n "$(ls .git/objects/pack/*.mtimes 2>/dev/null)" &&
git cat-file -p "$fresh" &&
! git cat-file -e "$old" 2>/dev/null &&
git fsck --full --strict &&
mv .git/objects/pack packs
'

t scale.cruft-config exact '
git init -q &&
echo live > live.txt && git add . && git commit -qm live &&
orphan=$(echo cfg-orphan | git hash-object -w --stdin) &&
git config gc.cruftPacks true &&
$G gc --no-prune -q &&
test -n "$(ls .git/objects/pack/*.mtimes 2>/dev/null)" &&
git cat-file -p "$orphan" &&
git fsck --full --strict &&
git count-objects -v | grep -E "^(count|garbage):" &&
mv .git/objects/pack packs && mv .git/objects/info info
'

t scale.submodule-shallow-clone exact '
git init -q lib &&
for i in 1 2 3 4; do
  echo "v$i" > lib/f.txt && git -C lib add . && git -C lib commit -qm "lib-$i"
done &&
git init -q super &&
git -C super -c protocol.file.allow=always submodule add -q "file://$PWD/lib" deps/lib &&
git -C super commit -qm "add sub" &&
$G -c protocol.file.allow=always clone --recurse-submodules --shallow-submodules -q "file://$PWD/super" dst &&
git -C dst/deps/lib rev-parse --is-shallow-repository &&
git -C dst/deps/lib rev-list --count HEAD &&
cat dst/deps/lib/f.txt &&
git -C dst/deps/lib fsck --full --strict &&
rm -rf dst super lib
'

t scale.submodule-update-depth exact '
git init -q lib &&
for i in 1 2 3 4; do
  echo "v$i" > lib/f.txt && git -C lib add . && git -C lib commit -qm "lib-$i"
done &&
git init -q super &&
git -C super -c protocol.file.allow=always submodule add -q "file://$PWD/lib" deps/lib &&
git -C super commit -qm "add sub" &&
$G clone -q "file://$PWD/super" dst &&
$G -C dst -c protocol.file.allow=always submodule update --init --depth 2 -q &&
git -C dst/deps/lib rev-parse --is-shallow-repository &&
git -C dst/deps/lib rev-list --count HEAD &&
cat dst/deps/lib/f.txt &&
git -C dst/deps/lib fsck --full --strict &&
rm -rf dst super lib
'

t scale.submodule-recommend-shallow exact '
git init -q lib &&
for i in 1 2 3 4; do
  echo "v$i" > lib/f.txt && git -C lib add . && git -C lib commit -qm "lib-$i"
done &&
git init -q super &&
git -C super -c protocol.file.allow=always submodule add -q "file://$PWD/lib" deps/lib &&
git -C super config -f .gitmodules submodule.deps/lib.shallow true &&
git -C super add .gitmodules &&
git -C super commit -qm "recommend shallow" &&
$G clone -q "file://$PWD/super" d1 &&
$G -C d1 -c protocol.file.allow=always submodule update --init --recommend-shallow -q &&
git -C d1/deps/lib rev-parse --is-shallow-repository &&
git -C d1/deps/lib rev-list --count HEAD &&
$G clone -q "file://$PWD/super" d2 &&
$G -C d2 -c protocol.file.allow=always submodule update --init --no-recommend-shallow -q &&
git -C d2/deps/lib rev-parse --is-shallow-repository &&
git -C d2/deps/lib rev-list --count HEAD &&
rm -rf d1 d2 super lib
'

t scale.large-history-bitmap-cruft exact '
git init -q &&
python3 - << "PY" | git fast-import --quiet
for i in range(1, 201):
    print(f"commit refs/heads/master")
    print(f"mark :{i}")
    print(f"committer Test <t@e> {1700000000 + i} +0000")
    msg = f"commit {i}\n"
    print(f"data {len(msg)}")
    print(msg, end="")
    if i > 1:
        print(f"from :{i-1}")
    body = f"payload {i}\n"
    print(f"M 100644 inline file{i % 20}.txt")
    print(f"data {len(body)}")
    print(body, end="")
PY
git checkout -qf master &&
orphan=$(echo large-orphan | git hash-object -w --stdin) &&
$G repack -adb -q &&
test -n "$(ls .git/objects/pack/*.bitmap 2>/dev/null)" &&
$G rev-list --use-bitmap-index --count --all &&
$G rev-list --use-bitmap-index --count --objects --all &&
git rev-list --use-bitmap-index --count --objects --all &&
$G gc --cruft --no-prune -q &&
test -n "$(ls .git/objects/pack/*.mtimes 2>/dev/null)" &&
git cat-file -p "$orphan" &&
git fsck --full --strict &&
mv .git/objects/pack packs && mv .git/objects/info info
'
