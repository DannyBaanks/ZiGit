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
t maint.stash-push exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo stage >f && git add f && echo work >f && echo extra >u &&
 $G stash push -u -m changes && $G stash list && $G stash show --stat &&
 $G stash show -p && git rev-parse stash stash^2 stash^3 &&
 git stash pop --index -q && git status --short && cat f u && git show :f
'
t maint.stash-keep exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo staged >f && git add f && echo work >f &&
 $G stash push --keep-index && cat f && git show :f && git stash list && git rev-parse stash
'
t maint.stash-path exact '
 git init -q && echo base >f && echo old >g && git add . && git commit -qm base &&
 echo a >f && echo b >g && $G stash push -m selected -- f &&
 cat f g && git stash show -p && git rev-parse stash
'
t maint.stash-store exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo update >f && id=$($G stash create save) && echo "$id" &&
 $G stash store -m first "$id" && echo more >f && git stash push -qm second &&
 $G stash list && $G stash drop && cat .git/logs/refs/stash && $G stash clear && git stash list
'
t maint.stash-pop exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo stage >f && git add f && echo work >f && echo extra >u &&
 git stash push -u -qm changes && $G stash pop --index &&
 git status --short && cat f u && git show :f && git stash list
'
t maint.stash-apply exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo saved >f && git stash push -q && $G stash apply &&
 git status --short && cat f && git stash list
'
t maint.stash-conflict exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo saved >f && git stash push -q && echo conflict >f && git commit -qam other &&
 $G stash pop -q
 result=$?
 cat f; git ls-files -u; git stash list; exit "$result"
'
t maint.stash-branch exact '
 git init -q && echo base >f && git add f && git commit -qm base &&
 echo saved >f && git stash push -q && $G stash branch topic &&
 git branch --show-current && cat f && git stash list
'
t maint.loosen exact '
 git init -q && git commit -qm base --allow-empty && echo gone>f && git add f && git commit -qm other &&
 tip=$(git rev-parse HEAD) && git repack -ad && git reset -q --hard HEAD^ &&
 git reflog expire --expire=all --all && $G repack -Adn &&
 git cat-file -p "$tip" && git count-objects -v && git fsck --strict && mv .git/objects/pack packs
'
t maint.stash-glob exact '
 git init -q && git commit --allow-empty -qm root && echo extra>u.txt && echo other>leave &&
 $G stash push -u -- ":(glob)**/*.txt" && $G stash list -1 && $G stash show --only-untracked &&
 git status --short && git stash pop -q && cat u.txt
'
t maint.tags exact '
 git init -q && git commit --allow-empty -qm root && git tag -am label example && $G fsck --tags
'
t maint.overflow exact '
 git init -q && git commit --allow-empty -qm root &&
 git cat-file commit HEAD | sed "s/1112911993/18446744073709551617/" |
 git hash-object -w --literally -t commit --stdin && $G fsck
'
t maint.bad-store exact '
 git init -q && git commit -qm root --allow-empty && $G stash store HEAD
'
t maint.log-verbose exact '
 git init -q && git commit -qm root --allow-empty && $G reflog expire --verbose --expire=never --expire-unreachable=never HEAD
'
t maint.stash-clear-error exact '
 git init -q && git commit -qm base --allow-empty && echo staged>f && git add f &&
 git stash push -q && $G stash clear extra
'
t maint.invalid-branch exact '
 git init -q && git commit -qm base --allow-empty && git rev-parse HEAD^{tree} >.git/refs/heads/invalid &&
 $G fsck
'
t maint.connectivity exact '
 git init -q && echo a>f && git add f && git commit -qm root &&
 id=$(git rev-parse HEAD:f) && bad=$(echo unrelated | git hash-object -w --stdin) &&
 mv .git/objects/${bad:0:2}/${bad:2} .git/objects/${id:0:2}/${id:2} &&
 $G fsck --connectivity-only
'
t maint.unknown-log exact '
 git init -q && git commit -qm base --allow-empty && $G reflog expire absent
'
t maint.gc-roots exact '
 git init -q && git config gc.reflogExpire never && git config gc.reflogExpireUnreachable never &&
 git commit --allow-empty -qm root && git worktree add --detach -q peer &&
 git -C peer commit -qm reflog-only --allow-empty && git -C peer commit --amend -qm detached --allow-empty &&
 echo peer >peer/staged && git -C peer add staged && echo main >staged && git add staged &&
 echo dead | git hash-object -w --stdin &&
 $G repack -adn && $G gc --no-cruft --prune=now --quiet &&
 git fsck --strict && git cat-file -p HEAD && git cat-file -p :staged &&
 git -C peer cat-file -p HEAD && git -C peer cat-file -p HEAD@{1} &&
 git -C peer cat-file -p :staged && git count-objects &&
 mv .git/objects/pack packs && mv .git/objects/info info
'
