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
