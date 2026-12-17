tree_seed='git init -q -b main && echo hello >a && git add a && git commit -qm start'
t tree-config exact "$tree_seed"' &&
 git worktree add -q wt &&
 $G config extensions.worktreeConfig true &&
 $G config --worktree foo.key main &&
 $G -C wt config foo.key shared &&
 $G -C wt config --worktree foo.key linked &&
 $G config foo.key && $G -C wt config foo.key && $G -C wt config --local foo.key'
t tree-noextension exact "$tree_seed"' && git worktree add -q wt && $G config --worktree foo.key value'
t tree-rebase exact "$tree_seed"' && git worktree add -q wt && $G rebase main wt'
t tree-bisect exact "$tree_seed"' && git worktree add -q wt && git -C wt checkout -q --detach &&
 touch .git/worktrees/wt/BISECT_LOG && echo wt >.git/worktrees/wt/BISECT_START &&
 $G switch wt; $G branch -f wt HEAD; $G branch -D wt'
