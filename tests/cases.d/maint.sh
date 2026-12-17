t maint.human exact '
 git init -q && echo foo | git hash-object -w --stdin &&
 $G count-objects -H && $G count-objects -Hv
'
t maint.refs exact '
 git init -q && git commit --allow-empty -qm base && git tag -am msg annotated &&
 $G pack-refs --all && cat .git/packed-refs && git show-ref -d
'
t maint.prune exact '
 git init -q && git commit -qm base --allow-empty &&
 echo dead | git hash-object -w --stdin &&
 echo staged >f && git add f &&
 $G prune -n && $G prune --expire=never && $G prune -v && git cat-file -p :f
'
t maint.worktrees exact '
 git init -q && git commit -qm base --allow-empty &&
 git worktree add -q --detach peer && git -C peer commit --allow-empty -qm hidden &&
 git -C peer commit --amend --allow-empty -qm detached &&
 echo staged >peer/file && git -C peer add file &&
 echo orphan | git hash-object -w --stdin &&
 $G prune --expire=now && git -C peer cat-file -p HEAD &&
 git -C peer cat-file -p HEAD@{1} && git -C peer cat-file -p :file
'
t maint.duplicates exact '
 git init -q && git commit --allow-empty -qm start && git repack -a &&
 $G prune-packed && git count-objects -v && git fsck --strict
'
t maint.repack exact '
 git init -q && echo content >file && git add . && git commit -qm base &&
 $G repack -adn && git verify-pack .git/objects/pack/*.idx && git fsck --strict &&
 git count-objects -v && git unpack-objects <.git/objects/pack/*.pack &&
 mv .git/objects/pack packs
'
t maint.gc exact '
 git init -q && git commit --allow-empty -qm base &&
 echo orphan | git hash-object -w --stdin &&
 $G gc --quiet --prune=now && git fsck --strict && git count-objects -v &&
 git show-ref && mv .git/objects/pack packs && mv .git/objects/info info
'
t maint.auto exact '
 git init -q && git config gc.auto 0 && git commit --allow-empty -qm base && $G gc --auto
'
t maint.reflog exact '
 git init -q && git commit -qm one --allow-empty && git commit -qm two --allow-empty &&
 $G reflog exists HEAD && $G reflog show && $G reflog delete HEAD@{1} &&
 cat .git/logs/HEAD && $G reflog expire --expire=all --all && git reflog
'
t maint.expire exact '
 git init -q && git commit -qm base --allow-empty && git commit -qm lost --allow-empty &&
 git reset -q HEAD^ && $G reflog expire --expire=never --expire-unreachable=now --all && git reflog
'
t maint.fsck exact '
 git init -q && git commit -qm base --allow-empty && git repack -ad &&
 echo orphan | git hash-object -w --stdin &&
 $G fsck --strict && $G fsck --unreachable && $G fsck --no-dangling &&
 $G fsck --lost-found && cat .git/lost-found/other/*
'
t maint.author exact '
 git init -q && git commit --allow-empty -qm base &&
 printf "tree %s\n\nmessage\n" "$(git rev-parse HEAD^{tree})" |
 git hash-object --literally -t commit -w --stdin &&
 $G fsck --connectivity-only && $G fsck
'
t maint.tree exact '
 git init -q && git commit --allow-empty -qm base &&
 id=$(echo a|git hash-object -w --stdin) &&
 printf "100644 blob %s\ta\n100644 blob %s\ta\n" "$id" "$id" | git mktree &&
 git config fsck.duplicateEntries warn && $G fsck --no-dangling &&
 git config fsck.duplicateEntries error && $G fsck --strict
'
t maint.missing exact '
 git init -q && echo a>f && git add f && git commit -qm root &&
 id=$(git rev-parse HEAD:f) && mv .git/objects/${id:0:2}/${id:2} out &&
 $G fsck --name-objects
'
