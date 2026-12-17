tools_history='
    export FILTER_BRANCH_SQUELCH_WARNING=1
    git init -q &&
    mkdir src && echo a >src/a && git add . && git commit -qm first &&
    echo b >other && git add . && git commit -qm middle &&
    echo c >>src/a && git commit -qam last &&
'
t tools.filter-ident exact "$tools_history"'
    $G filter-branch --env-filter "GIT_AUTHOR_EMAIL=rewritten@example.org" \
        --msg-filter "sed s/first/new/" -- HEAD >/dev/null &&
    git rev-list --pretty=raw HEAD && git show-ref && git status --porcelain &&
    test ! -e .git-rewrite
'
t tools.filter-commit exact "$tools_history"'
    $G filter-branch --commit-filter "if test \"\$GIT_COMMIT\" = $(git rev-parse HEAD^); then skip_commit \"\$@\"; else git commit-tree \"\$@\"; fi" HEAD >/dev/null &&
    git rev-list --parents HEAD && git show-ref
'
t tools.filter-parent exact "$tools_history"'
    $G filter-branch --parent-filter "sed s/.*//" HEAD~1..HEAD >/dev/null &&
    git log --format=raw && git show-ref
'
t tools.filter-tree exact "$tools_history"'
    $G filter-branch -d temp --original refs/save --tree-filter "mv src/a moved" HEAD >/dev/null &&
    git show-ref && git ls-files -s && git status --porcelain &&
    test ! -e temp && test -f moved && test ! -d src
'
t tools.filter-prune exact "$tools_history"'
    $G filter-branch --index-filter "git rm --cached --ignore-unmatch -q other" --prune-empty >/dev/null &&
    git rev-list --parents HEAD && git show-ref && git status --porcelain
'
t tools.filter-subdirectory exact "$tools_history"'
    git branch earlier HEAD~ &&
    $G filter-branch --subdirectory-filter src earlier HEAD >/dev/null &&
    git show-ref && git log --format=raw && git status --porcelain
'
t tools.filter-tags exact "$tools_history"'
    git tag -m "tag message" annotated HEAD~1 && git tag light &&
    $G filter-branch --msg-filter "sed s/first/renamed/" --tag-name-filter "sed s,^,archive/," HEAD >/dev/null &&
    git cat-file tag archive/annotated && git show-ref
'
t tools.filter-refused exact "$tools_history"'
    $G filter-branch --msg-filter false >/dev/null
    echo $? && git show-ref && test ! -e .git-rewrite
'
t tools.filter-force exact "$tools_history"'
    $G filter-branch --msg-filter "echo changed" >/dev/null &&
    ! $G filter-branch HEAD >/dev/null &&
    $G filter-branch --force --msg-filter "echo replaced" >/dev/null &&
    git show-ref && git log --format=raw
'
t tools.filter-dirty exact "$tools_history"'
    echo unsaved >>other && $G filter-branch HEAD
'
