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
