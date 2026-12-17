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
t perf.each exact '
git init -q && git init -q one && git init -q two &&
git config --add run.repo one && git config --add run.repo two &&
$G for-each-repo --config=run.repo -- rev-parse --show-toplevel
'
t perf.unpack exact '
git init -q && blob=$(printf "a\0b" | git hash-object -w --stdin) &&
name=$($G unpack-file "$blob") && [[ $name == .merge_file_?????? ]] &&
stat -c %a "$name" && cat "$name"
'
t perf.unpack-tree exact 'git init -q && git commit -qm base --allow-empty && $G unpack-file HEAD'
t perf.stage exact 'git init -q && echo a >a && $G stage a && git ls-files -s'
t perf.init-db exact '$G init-db -q && git rev-parse --git-dir'
t perf.fsck-objects exact 'git init -q && git commit -qm base --allow-empty && $G fsck-objects'
t perf.local-time exact '
git init -q && unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE &&
TZ=Asia/Kathmandu $G commit -qm local --allow-empty &&
git cat-file -p HEAD | awk "/^(author|committer)/ {print \$NF}" &&
rm -rf .git
'
t perf.maintenance-refs exact '
git init -q && git commit -qm one --allow-empty && git branch other &&
git config maintenance.gc.enabled false && git config maintenance.pack-refs.enabled true &&
$G maintenance run && cat .git/packed-refs
'
t perf.maintenance-config exact '
git init -q && $G maintenance register --config-file cfg &&
git config -f cfg --get-all maintenance.repo && $G maintenance unregister --config-file cfg &&
$G maintenance unregister --config-file cfg --force
'
t perf.maintenance-invalid exact 'git init -q && $G maintenance run --task=missing'
t perf.maintenance-duplicate exact 'git init -q && $G maintenance run --task=gc --task=gc'
t perf.maintenance-auto exact '
git init -q && git commit -qm one --allow-empty &&
$G maintenance run --auto && git count-objects -v
'
t perf.maintenance-loose exact '
git init -q && git commit -qm one --allow-empty &&
$G maintenance run --task=loose-objects >pack-id && test -s pack-id && git count-objects -v | grep -E "^(count|packs|in-pack):" &&
$G maintenance run --task=loose-objects >pack-id && test ! -s pack-id && git count-objects -v | grep -E "^(count|packs|in-pack):" &&
git fsck --strict && rm -rf .git/objects/pack
'
t perf.maintenance-graph exact '
git init -q && git commit -qm one --allow-empty &&
$G maintenance run --task=commit-graph && git commit-graph verify &&
git rev-list --all --count && rm -rf .git/objects/info
'
t perf.redundant exact 'git init -q && $G pack-redundant --i-still-use-this --all </dev/null'
t perf.redundant-refuse exact 'git init -q && $G pack-redundant --all </dev/null'
