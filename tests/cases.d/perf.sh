t perf.graph exact '
git init -q && git commit -qm one --allow-empty && git branch side &&
git commit -qm two --allow-empty && git commit-graph write --reachable &&
$G rev-list --all --count && $G -c core.commitGraph=false rev-list --count --all &&
git commit -qm three --allow-empty && $G rev-list --all --count &&
git replace HEAD HEAD~1 && $G rev-list --all --count
'
for hash in sha1 sha256; do
t perf.midx-$hash exact '
git init -q --object-format='$hash' &&
echo hi >f && git add f && git commit -qm one && git repack -ad &&
echo bye >>f && git commit -qam two && git repack -d &&
$G multi-pack-index write &&
cp .git/objects/pack/multi-pack-index saved && git hash-object saved &&
git multi-pack-index verify && $G multi-pack-index verify &&
$G log --oneline && $G cat-file -p HEAD:f
'
done
t perf.midx-empty exact 'git init -q && $G multi-pack-index write'
t perf.midx-expire exact '
git init -q && git commit -qm one --allow-empty && git repack -ad &&
git commit -qm two --allow-empty && git repack -d &&
$G multi-pack-index write && $G multi-pack-index repack &&
$G multi-pack-index expire && git multi-pack-index verify &&
git fsck --strict && git count-objects -v | grep "^packs:" &&
rm -rf .git/objects/pack
'
