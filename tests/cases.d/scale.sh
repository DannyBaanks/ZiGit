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
