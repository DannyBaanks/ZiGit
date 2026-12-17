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
t tree-mv exact "$tree_seed"' && mkdir -p dir/sub && echo file >dir/sub/file && git add dir &&
 $G mv -n dir renamed && $G mv -v dir renamed && $G mv a A && git ls-files -s && cat A renamed/sub/file'
t tree-mv-force exact "$tree_seed"' && echo different >b && git add b && echo edit >>a &&
 $G mv -fv a b && git show :b && cat b && git status --short'
t tree-mv-skip exact "$tree_seed"' && mkdir d && $G mv -vk missing a d && git ls-files'
t tree-mv-exists exact "$tree_seed"' && touch b && $G mv a b'
t tree-mv-sparse exact "$tree_seed"' && mkdir d && touch d/x && git add d && git commit -qm dir &&
 git sparse-checkout set && $G mv d/x x'
t tree-clean exact "$tree_seed"' && mkdir -p foo/bar build && touch foo/bar/tmp foo/keep build/a a.o temp &&
 printf "*.o\nbuild/\n" >.gitignore && git add .gitignore &&
 $G clean -nd -e keep && $G clean -ndX && $G clean -fdx -e keep && ls foo && git status --short'
t tree-clean-force exact "$tree_seed"' && touch untracked && $G clean'
t tree-clean-nested exact "$tree_seed"' && git init -q nested && touch nested/f &&
 $G clean -nd && $G clean -ffd && test ! -d nested'
t tree-clean-config exact "$tree_seed"' && git config clean.requireForce false && touch x && $G clean -q && test ! -f x'
grep_seed='git init -q -b main && mkdir -p d/n &&
 printf "int fun()\n{\n  foo foo\n  bar\n}\n\nnext()\n" >a &&
 printf "Foo bar\nfoo_bar\nFOO\n" >d/b && echo "abcd 123" >d/n/c &&
 git add . && git commit -qm files'
t tree-grep-source exact "$grep_seed"' && echo local >>a && echo staged >>d/b && git add d/b &&
 $G grep -n local && $G grep --cached -i staged && $G grep -w -n foo HEAD -- a'
t tree-grep-bre exact "$grep_seed"' && $G grep -Gno "\(foo\|bar\)\+" && $G grep -Eio "([[:digit:]]{2,3}|foo)+"'
t tree-grep-fixed exact "$grep_seed"' && $G grep -F -h "fun()" && $G grep -Hinow foo -- d'
t tree-grep-expr exact "$grep_seed"' && $G grep -i \( -e foo --or -e bar \) --and --not -e _'
t tree-grep-context exact "$grep_seed"' && $G grep -n -A1 -B1 -p foo && $G grep -W bar && $G grep -nC1 --heading --break -i foo'
t tree-grep-list exact "$grep_seed"' && $G grep -l foo && $G grep -L foo && $G grep -civ foo && $G grep --max-depth=1 -n . -- d'
t tree-grep-untracked exact "$grep_seed"' && echo foo >extra && echo extra >.gitignore && $G grep --untracked foo && $G grep --no-index foo'
t tree-grep-config exact "$grep_seed"' && git config grep.patternType extended && git config grep.lineNumber true && $G grep "foo|bar" -- "d/*"'
t tree-grep-absent exact "$grep_seed"' && $G grep -e NOMATCH'
t tree-grep-noindex exact 'mkdir outside && cd outside && echo hi >a && $G grep --no-index -n hi'
t tree-grep-perl exact "$grep_seed"' && $G grep -Po "\d+"'
sparse_seed='git init -q -b main && mkdir -p a/b a/c x &&
 echo root >top && echo mid >a/mid && echo b >a/b/f && echo c >a/c/f && echo x >x/f &&
 git add . && git commit -qm files'
t tree-sparse-cone exact "$sparse_seed"' &&
 $G sparse-checkout init && git ls-files -t && $G sparse-checkout set a/b &&
 $G sparse-checkout list && cat .git/info/sparse-checkout && git ls-files -t &&
 cat top a/mid a/b/f && test ! -e x && test ! -e a/c &&
 $G sparse-checkout add x && $G sparse-checkout list && cat x/f &&
 $G sparse-checkout disable && git ls-files -t && cat a/c/f && git status --porcelain'
t tree-sparse-pattern exact "$sparse_seed"' &&
 $G sparse-checkout set --no-cone "/a/" "!/a/c/" && $G sparse-checkout list &&
 git ls-files -t && test ! -e top && test ! -e a/c && cat a/b/f &&
 printf "/x/\n" | $G sparse-checkout add --stdin && git ls-files -t && cat x/f'
t tree-sparse-dirty exact "$sparse_seed"' &&
 echo edited >>x/f && $G sparse-checkout set a && cat x/f && git ls-files -t &&
 git restore x/f && $G sparse-checkout reapply && test ! -e x/f && git ls-files -t'
t tree-sparse-linked exact "$sparse_seed"' && git sparse-checkout set a/b &&
 $G worktree add -q linked && git -C linked ls-files -t && $G -C linked sparse-checkout set x &&
 git -C linked sparse-checkout list && git sparse-checkout list && cat linked/x/f'
t tree-sparse-dest exact "$sparse_seed"' && git sparse-checkout set a && $G mv top x/new'
t tree-sparse-file exact "$sparse_seed"' && $G sparse-checkout set top'
