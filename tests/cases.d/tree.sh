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
t tree-add-list exact "$tree_seed"' &&
 $G worktree add -b feature linked &&
 $G worktree add -d --no-checkout --lock alt &&
 $G worktree add --orphan empty &&
 $G -C linked worktree list --porcelain && $G worktree list -v &&
 cat linked/a && git -C linked status --porcelain && cat .git/worktrees/linked/logs/HEAD'
t tree-list-nul exact "$tree_seed"' && git worktree add -q wt && $G worktree list --porcelain -z | tr "\000" "\n"'
t tree-move exact "$tree_seed"' && $G worktree add -q wt &&
 $G worktree lock --reason busy wt && $G worktree remove wt
 $G worktree unlock wt && $G worktree move wt moved &&
 git -C moved rev-parse --git-dir && $G worktree remove moved'
t tree-dirty exact "$tree_seed"' && git worktree add -q wt && echo dirt >>wt/a && $G worktree remove wt'
t tree-prune exact "$tree_seed"' && git worktree add -q wt && mv wt lost &&
 $G worktree prune -n && $G worktree list --porcelain && $G worktree prune -v'
t tree-repair exact "$tree_seed"' && git worktree add -q wt && mv wt moved &&
 $G worktree repair moved && $G worktree list'
t tree-occupied exact "$tree_seed"' && $G worktree add second main'
t tree-reset-branch exact "$tree_seed"' && git branch old && $G worktree add -B old dir && git -C dir status --porcelain'
t tree-copyconfig exact "$tree_seed"' && git config extensions.worktreeConfig true &&
 git config --worktree foo.key copied && $G worktree add wt && git -C wt config foo.key'
t tree-orphan exact 'git init -q -b main && $G worktree add wt && $G worktree list && $G worktree add --no-checkout other'
t tree-lock-reason exact "$tree_seed"' && git worktree add -q wt && $G worktree lock --reason busy wt && cat .git/worktrees/wt/locked'
t tree-invalid-head exact "$tree_seed"' && git switch -q --orphan none && $G worktree add new'
