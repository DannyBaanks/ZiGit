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

# The oracle's quilt shell script expands the path to rebase-apply
# unquoted. Give it a whitespace-free spelling inside our sandbox.
tools_quilt='
    git init -q &&
    export GIT_DIR=/proc/$BASHPID/cwd/.git &&
    mkdir queue && echo original >f && git add f && git commit -qm start &&
    echo changed >f &&
    { printf "Date: Sun, 10 Apr 2005 12:00:00 +0200\n\n"; git diff; } >queue/one.patch &&
    git add f && echo final >f &&
    { printf "From: Second Person <b@e>\nDate: Mon, 11 Apr 2005 11:00:00 +0000\nSubject: [RFC] [PATCH] second\n\nbody\n\n"; git diff; } >queue/two.patch &&
    git restore --staged --worktree f &&
    printf "# comment\none.patch -p1\n\ntwo.patch\n" >queue/series &&
'
t tools.quilt-series exact "$tools_quilt"'
    $G quiltimport --author "First Person <a@e>" --patches queue --keep-non-patch &&
    git log --format=raw && git ls-files -s && cat f && git reflog
'
t tools.quilt-dry exact "$tools_quilt"'
    QUILT_PATCHES=queue $G quiltimport -n && git show-ref && cat f
'
t tools.quilt-custom exact "$tools_quilt"'
    echo one.patch >list &&
    $G quiltimport --series list --author "Test <t@e>" --patches queue &&
    git cat-file commit HEAD && cat f
'
t tools.quilt-missing exact "$tools_quilt"'
    $G quiltimport --patches absent
'
t tools.quilt-author exact "$tools_quilt"'
    $G quiltimport --patches queue --author invalid
'
t tools.env-names exact '
    $G sh-i18n--envsubst --variables "\$one \${_b2} \$one \$1 \${not-default} \$\$last"
'
t tools.env-substitute exact '
    text="\$a \${b} \$not_allowed \$gone \${b:-value} \$1 \$\$a"
    printf "%s\n" "$text" | a="one two" b=three not_allowed=four $G sh-i18n--envsubst "\$a \$b \$gone"
'
t tools.env-errors exact '
    $G sh-i18n--envsubst && $G sh-i18n--envsubst first second && $G sh-i18n--envsubst a b c
'
t tools.report exact '
    git init -q && mkdir -p .git/hooks &&
    touch .git/hooks/pre-commit .git/hooks/no-such-hook &&
    chmod +x .git/hooks/pre-commit .git/hooks/no-such-hook &&
    GIT_EDITOR=: $G bugreport -o sub/dir -s demo &&
    sed -n "1,/^\[System Info\]/p; /^\[Enabled Hooks\]/,\$p" sub/dir/git-bugreport-demo.txt
'
t tools.report-duplicate exact '
    touch git-bugreport-demo.txt && GIT_EDITOR=: $G bugreport --suffix demo
'
t tools.diagnose exact '
    git init -q && echo file >f && git add f && git commit -qm file &&
    $G diagnose --mode=stats -o reports -s example >out &&
    unzip -Z1 reports/git-diagnostics-example.zip &&
    unzip -p reports/git-diagnostics-example.zip objects-local.txt | grep ^Total &&
    grep -q "Available space" out
'
t tools.diagnose-all exact '
    git init -q && GIT_EDITOR=: $G bugreport --diagnose=all -s test >out &&
    unzip -p git-diagnostics-test.zip .git/HEAD &&
    unzip -Z1 git-diagnostics-test.zip | sort
'
t tools.diagnose-mode exact '
    git init -q && $G diagnose --mode=invalid
'
t tools.imap-to exact '
    $G imap-send --to </dev/null
'
t tools.imap-folder exact '
    $G imap-send --no-curl </dev/null
'
t tools.imap-empty exact '
    $G -c imap.folder=Drafts -c imap.tunnel=false imap-send --no-curl </dev/null
'
t tools.imap-tunnel exact '
    git init -q && echo contents >file && git add file && git commit -qm example &&
    git format-patch --stdout --root >mbox &&
    cat >server <<\SERVER &&
printf "* PREAUTH [CAPABILITY IMAP4rev1 LITERAL+] ready\r\n"
while read -r id op rest
do
    echo "$id $op $rest" >>protocol
    case "$op" in
    APPEND)
        bytes=${rest##*\{}
        dd bs=1 count="${bytes%%+*}" of=message 2>/dev/null
        read -r trailer
        ;;
    LOGOUT*) printf "%s OK bye\r\n" "$id"; exit ;;
    esac
    printf "%s OK received\r\n" "$id"
done
SERVER
    $G -c imap.folder=Drafts -c imap.tunnel="sh server" imap-send --no-curl <mbox &&
    cat protocol message
'
