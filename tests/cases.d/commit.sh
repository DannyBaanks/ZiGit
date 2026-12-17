t f3.init.config exact 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.defaultBranch GIT_CONFIG_VALUE_0=trunk $G init r && $G init -qbmain s'
t f3.init.hint exact 'GIT_CONFIG_GLOBAL=/dev/null $G init r && GIT_CONFIG_GLOBAL=/dev/null $G init -q s'
t f3.init.gitdir exact 'GIT_DIR=repo.git $G init -b topic && GIT_DIR=repo.git $G init'
t f3.init.env-work exact 'GIT_WORK_TREE=. GIT_DIR=meta $G init && cat meta/config'
t f3.init.bare exact 'GIT_DIR=x.git $G init --bare && $G init --bare -qbdev nested.git'
t f3.init.separate exact '$G init --separate-git-dir=meta.git r && cat r/.git && $G init r && git -C r rev-parse --absolute-git-dir'
t f3.init.move exact 'git init -q r && git -C r commit --allow-empty -qm first && $G init --separate-git-dir meta.git r && $G init --separate-git-dir=new.git r && git -C r log --oneline'
t f3.init.incompatible exact '$G init --bare --separate-git-dir=repo.git'
t f3.init.reinit exact 'git init -q r && $G init -q -b ignored r && $G init --initial-branch=trunk r'
t f3.init.bad exact '$G init -b bad..branch r'

# A diamond with a shared base and skewed clocks. Real Git constructs
# the fixture independently of both commit and the walker under test.
f3_history='
git init -q &&
tree=$(git write-tree) &&
root=$(git commit-tree "$tree" -m root) &&
left=$(GIT_COMMITTER_DATE="1112914010 +0430" git commit-tree "$tree" -p "$root" -m left) &&
right=$(GIT_COMMITTER_DATE="1112913010 +0530" git commit-tree "$tree" -p "$root" -m right) &&
side=$(GIT_COMMITTER_DATE="1112912510 +0530" git commit-tree "$tree" -p "$right" -m side) &&
tip=$(git commit-tree "$tree" -p "$left" -p "$side" -m "two
lines" -m "body" -m "end") &&
git update-ref HEAD "$tip" &&
git branch topic "$side" && git tag -a release -m tag && git tag other &&
'
for style in medium full short fuller raw oneline; do
    t f3.log.$style exact "$f3_history"'$G log --pretty='"$style"
done
for style in default iso iso-strict rfc short raw unix; do
    t f3.log.date-$style exact "$f3_history"'$G log --format="%ad %cd" --date='"$style"
done
t f3.log.default exact "$f3_history"'$G log'
t f3.log.fields exact "$f3_history"'$G log --format="%H %h %T %t %P %p%n%an %ae %ad %cn %ce %cd%n%s%n%b:%B%%%x00%d"'
t f3.log.relative exact "$f3_history"'$G log --format="%ar %cr %aI %cD %at %cs"'
t f3.log.format exact "$f3_history"'$G log --pretty=format:%h:%s --abbrev=12 && $G log --pretty=tformat:%h'
t f3.log.oneline-short exact "$f3_history"'$G log --oneline --decorate'
t f3.log.decorated exact "$f3_history"'git pack-refs --all && $G log --decorate=short --abbrev-commit'
t f3.log.topo exact "$f3_history"'$G log --topo-order --oneline'
t f3.log.date-order exact "$f3_history"'$G log --date-order --oneline'
t f3.log.reverse exact "$f3_history"'$G log --reverse --skip=1 --max-count=3 --oneline'
t f3.log.ranges exact "$f3_history"'$G log topic.. --oneline && $G log HEAD ^HEAD^ --format=%s && $G log HEAD~2..topic -n 2'
t f3.log.filters exact "$f3_history"'$G log --first-parent -2 && $G log --no-merges -n2 && $G log --merges --pretty=fuller'
t f3.log.all exact "$f3_history"'git checkout -q --detach HEAD^ && git commit -qm extra --allow-empty && $G log --all --decorate --oneline'
t f3.log.ties exact 'git init -q && git commit -qm root --allow-empty && git checkout -qb side && git commit -qm second --allow-empty && git checkout -q master && git commit -qm first --allow-empty && git merge -qm merge side && $G log --oneline && $G log --format=%s --topo-order && $G log --format=%s --date-order'
t f3.log.sha256 exact 'git init -q --object-format=sha256 && git commit -qm "" --allow-empty --allow-empty-message && $G log && $G log --oneline && $G log --format="%T %h %p %s"'
t f3.log.unborn exact 'git init -qbmain && $G log'
t f3.log.unknown exact 'git init -q && $G log missing'
t f3.log.bad-format exact 'git init -q && $G log --pretty=bogus'
t f3.rev-list.walk exact "$f3_history"'$G rev-list --reverse --max-count=3 HEAD && $G rev-list --count --all && $G rev-list --topo-order --all'
t f3.rev-list.range exact "$f3_history"'$G rev-list --count HEAD^..HEAD && $G rev-list HEAD ^topic && $G rev-list --format="%h %p" HEAD'

f3_base='git init -q && echo one >a && echo two >b && git add a b && git commit -qm base && '
f3_inspect='git cat-file commit HEAD && cat .git/logs/HEAD .git/logs/refs/heads/master && git fsck --strict'
t f3.commit.summary exact 'git init -q && $G commit --allow-empty -m first -m body && $G commit --allow-empty --no-verify -m "two
lines" && '"$f3_inspect"
t f3.commit.staged exact 'git init -q && echo one >a && git add a && echo two >a && $G commit -qmone -m "next" && git show HEAD:a && git status --short && '"$f3_inspect"
t f3.commit.sha256 exact 'git init -q --object-format=sha256 && mkdir sub && echo x >sub/f && git add sub && (cd sub && $G commit -qm msg) && '"$f3_inspect"
t f3.commit.amend-root exact "$f3_base"'GIT_AUTHOR_NAME=Other GIT_COMMITTER_DATE="1112999999 +0400" $G commit --amend --no-edit -q && '"$f3_inspect"
t f3.commit.amend exact "$f3_base"'$G commit -qm old --allow-empty && $G commit --allow-empty --amend -m new --author="Jane Doe <jane@example.com>" && '"$f3_inspect"
t f3.commit.amend-merge exact "$f3_history"'$G commit --amend -qm updated && '"$f3_inspect"
t f3.commit.amend-unborn exact 'git init -q && $G commit --amend --no-edit'
t f3.commit.amend-empty exact 'git init -q && git commit --allow-empty -qm root && $G commit --amend --no-edit'
t f3.commit.detached exact "$f3_base"'git checkout -q --detach && $G commit --allow-empty -m detached && '"$f3_inspect"
t f3.commit.all exact "$f3_base"'echo changed >a && rm b && echo new >untracked && $G commit -qam update && git ls-files -s && git status --short && '"$f3_inspect"
t f3.commit.all-subdir exact "$f3_base"'chmod +x a && rm b && ln -s a b && mkdir sub && (cd sub && $G commit --all --quiet --message=changed) && git ls-tree HEAD && '"$f3_inspect"
t f3.commit.all-abort exact "$f3_base"'echo changed >a && rm b && { $G commit -am ""; echo $?; git ls-files -s; git status --short; }'
t f3.commit.file exact 'git init -q && printf "\nsubject  \n\n\n# keep\nbody\t " >input && $G commit --allow-empty --cleanup=whitespace -F input && cat .git/COMMIT_EDITMSG && '"$f3_inspect"
t f3.commit.strip exact 'git init -q && printf "# no\n\nsubject  \n\n# skip\n\nbody  " | $G commit --allow-empty --cleanup=strip -F - && cat .git/COMMIT_EDITMSG && '"$f3_inspect"
t f3.commit.verbatim exact 'git init -q && printf "\nsubject   \n\n# keep\nbody" | $G commit --allow-empty --cleanup=verbatim -F - && '"$f3_inspect"
t f3.commit.sign exact 'git init -q && $G commit -sm msg --allow-empty && $G commit --allow-empty --signoff -m subject -m "Signed-off-by: C O Mitter <committer@example.com>" && '"$f3_inspect"
t f3.commit.author exact 'git init -q && $G commit --allow-empty --author="New Author <a@b>" --date="2001-02-03T04:05:06+05:30" -m subject && $G commit --author="new author" --allow-empty --date="@1112912053 -0700" -m match && '"$f3_inspect"
t f3.commit.ident exact 'git init -q && unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL && git config user.name Local && git config user.email local@host && $G commit --allow-empty -m config && '"$f3_inspect"
t f3.commit.global exact 'git init -q && unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL && export GIT_CONFIG_GLOBAL=$PWD/globals && git config --global user.name Global && git config --global user.email global@host && $G commit --allow-empty -m global && '"$f3_inspect"
t f3.commit.missing-ident exact 'git init -q && unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL EMAIL && $G commit -m msg --allow-empty'
t f3.commit.implicit-committer exact 'git init -q && unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL && $G commit -m msg --allow-empty && git log -1 --format="%an <%ae> | %cn <%ce>"'
t f3.commit.implicit-author exact 'git init -q && unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL EMAIL && $G commit -m msg --allow-empty && git log -1 --format="%an <%ae> | %cn <%ce>"'
t f3.commit.missing-name exact 'git init -q && unset GIT_AUTHOR_NAME && git config user.useConfigOnly true && $G commit -m msg --allow-empty'
t f3.commit.missing-committer exact 'git init -q && unset GIT_COMMITTER_EMAIL && git config user.useConfigOnly true && $G commit -m msg --allow-empty'
t f3.commit.empty-name exact 'git init -q && GIT_AUTHOR_NAME="" $G commit -m msg --allow-empty'
t f3.commit.invalid-date exact 'git init -q && $G commit -m msg --date=nonsense --allow-empty'
t f3.commit.bad-author exact 'git init -q && $G commit -m msg --author=nobody'
t f3.commit.invalid-cleanup exact 'git init -q && $G commit -m msg --cleanup=invalid'
t f3.commit.missing-file exact 'git init -q && $G commit -F absent'
t f3.commit.incompatible exact 'git init -q && $G commit -m msg -F foo'
t f3.commit.no-editor exact 'git init -q && echo text >a && git add a && GIT_EDITOR=false $G commit'
t f3.commit.empty-message exact 'git init -q && $G commit --allow-empty -m ""'
t f3.commit.allow-empty-message exact 'git init -q && $G commit --allow-empty --allow-empty-message -m "" && '"$f3_inspect"
t f3.commit.nothing exact 'git init -q && $G commit -m nothing'
t f3.commit.clean exact "$f3_base"'$G commit -qm nothing'
t f3.commit.untracked exact "$f3_base"'touch z c && $G commit -m nothing'
t f3.commit.unstaged exact "$f3_base"'echo changed >a && rm b && $G commit -m nothing'
t f3.commit.index-lock exact "$f3_base"'echo other >.git/index.lock && $G commit -am fail'
t f3.commit.ref-lock exact "$f3_base"'echo changed >a && echo other >.git/HEAD.lock && { $G commit -am fail; echo $?; git status --short; cat .git/HEAD.lock; }'
t f3.commit.bare exact 'git init -q --bare && $G commit -m fail'
t f3.commit.sign-only exact 'git init -q && $G commit --allow-empty -m "Signed-off-by: hula"'
t f3.commit.hook-bypass exact 'git init -q && printf "#!/bin/sh\nexit 1\n" >.git/hooks/pre-commit && chmod +x .git/hooks/pre-commit && $G commit --no-verify --allow-empty -m good'
t f3.commit.no-edit exact 'git init -q && $G commit --allow-empty --no-edit'
t f3.commit.index-env exact 'git init -q && export GIT_INDEX_FILE=$PWD/custom && echo x >a && git add a && $G commit -qm msg && git ls-tree HEAD'
t f3.commit.unmerged exact "$f3_base"'o=$(git rev-parse HEAD:a) && git update-index --force-remove a && printf "100644 %s 2\ta\n" "$o" | git update-index --index-info && $G commit -m unresolved'
t f3.init.implicit-bare exact 'GIT_DIR=meta $G init --separate-git-dir=repo.git'
t f3.init.test-default exact 'GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME=topic $G init r && GIT_DEFAULT_HASH=sha256 $G init s'
t f3.log.end-options exact "$f3_history"'git update-ref refs/heads/--source HEAD && $G log --end-of-options --source'
t f3.log.alias exact "$f3_history"'git config pretty.one "format:%s" && git config pretty.two one && $G log -z --pretty=two && $G log -z --format="%al %cl %e"'
t f3.log.encoding exact 'git init -q && git config i18n.commitEncoding ISO8859-1 && printf "caf\351\n\nma\361ana\n" | git commit -q --allow-empty -F - && $G log --format="%e %B" && git config --unset i18n.commitEncoding && $G log --format="%e %s %b"'
t f3.rev-list.format exact "$f3_history"'$G rev-list --pretty=format:%P%n%p HEAD && $G rev-list --no-commit-header --format=%B HEAD && $G rev-list --header HEAD'
t f3.init.symlink exact 'git init -q w && mv w/.git w/here && ln -s here w/.git && $G init --separate-git-dir=store w && cat w/here w/.git store/config && git -C w rev-parse --absolute-git-dir'
t f3.init.reuse exact 'git init -q --separate-git-dir=store.git w && $G init --separate-git-dir=store.git -b ignored second && cat second/.git && git -C second symbolic-ref HEAD'
t f3.commit.detached-clean exact "$f3_base"'git checkout -q --detach && { $G commit -m unchanged; echo $?; git commit --allow-empty -qm extra && $G commit -m unchanged; }'
t f3.commit.staged-summary exact 'git init -qbtopic && echo a >a && git add a && { $G commit -m first | sed -n "1,2p"; test "${PIPESTATUS[0]}" = 0 && git log -1 --format="%h %T"; }'
# Simulate a coarse filesystem clock. Replacing the index must not hide
# a same-size change with mtime equal to that of the old index.
t f3.commit.racy exact 'git init -q && git config core.trustctime false && git config core.checkStat minimal && echo one >a && touch -t 202012121212 a && git add a && touch -r a .git/index && echo two >a && touch -r .git/index a && $G commit -qm racy && git show HEAD:a && git status --short'
