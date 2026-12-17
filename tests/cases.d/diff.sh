t diff.no-index exact 'printf "f\n\nold" >a; printf "f\n\nnew\n\nold" >b; $G diff --no-index a b'
t diff.binary exact 'printf "abc\0def" >a; echo x >b; $G diff --no-index --no-prefix a b'
t diff.text exact 'printf "abc\0def" >a; echo x >b; $G diff --no-index --text --full-index a b'
t diff.same exact 'echo x >a; cp a b; $G diff --no-index a b'
t diff.missing exact 'echo x >a; $G diff --no-index a absent'
t diff.space exact 'echo x >"a b"; $G diff --no-index --src-prefix=orig/ --dst-prefix=new/ /dev/null "a b"'
t diff.minimal exact 'printf "a\nb\na\na\nb\n" >a; printf "b\na\nb\na\n" >b; $G diff --no-index --minimal --no-indent-heuristic -U0 a b'
t diff.context exact 'seq 60 >a; sed "3s/.*/a/;8s/.*/b/;40s/.*/c/" a >b; $G diff --no-index --unified=1 --inter-hunk-context=2 a b'
t diff.func exact 'printf "_func  \n{\n  a\n}\n\n\$next\n  b\n" >a; sed "s/^  ./  c/" a >b; $G diff --no-index -U0 a b'
t diff.link exact 'echo a >a; ln -s a b; $G diff --no-index --raw -p -z a b'

diff_history='
git init -q
mkdir -p sub/deep
printf "int main()\n{\n  old\n}\n" >sub/deep/code
echo gone >gone
echo plain >type
ln -s one link
echo unchanged >mode
echo top >top
git add . && git commit -qm first
sed -i s/old/new/ sub/deep/code
rm gone type link
ln -s two link
ln -s dest type
chmod +x mode
echo staged >top
touch empty
printf "a\0b" >bin
echo hi >"with space"
echo a >"$(printf "tab\tname")"
git add -A'
diff_commits="$diff_history
git commit -qm second"
diff_work="$diff_history"'
echo unstaged >>top
rm empty link
echo newer >sub/deep/code
echo other >untracked
chmod -x mode'
t diff.tree exact "$diff_commits"'; $G diff-tree HEAD'
t diff.tree-r exact "$diff_commits"'; $G diff-tree -r HEAD^ HEAD'
t diff.tree-t exact "$diff_commits"'; $G diff-tree -t --abbrev=9 HEAD'
t diff.tree-root exact "$diff_commits"'; $G diff-tree --root -p HEAD^'
t diff.tree-no-root exact "$diff_commits"'; $G diff-tree HEAD^'
t diff.tree-stdin exact "$diff_commits"'; git rev-list HEAD | $G diff-tree --root -r --stdin'
t diff.tree-path exact "$diff_commits"'; $G diff-tree -r -z --name-status HEAD -- sub/'
t diff.tree-noid exact "$diff_commits"'; $G diff-tree -p --no-commit-id HEAD -- sub/deep/code'
t diff.tree-silent exact "$diff_commits"'; $G diff-tree --quiet HEAD'
t diff.tree-empty exact "$diff_commits"'; $G diff-tree --exit-code HEAD HEAD'
t diff.tree-arg exact "$diff_commits"'; $G diff-tree -r HEAD^ HEAD sub'
t diff.commits exact "$diff_commits"'; $G diff HEAD^ HEAD'
t diff.range exact "$diff_commits"'; $G diff HEAD~1..HEAD --name-status'
t diff.range-open exact "$diff_commits"'; $G diff --raw HEAD~1..'
t diff.range-reverse exact "$diff_commits"'; $G diff -R --full-index HEAD^..HEAD'
t diff.commit-staged exact "$diff_work"'; $G diff --cached HEAD'
t diff.staged exact "$diff_work"'; $G diff --staged --name-only -z'
t diff.cached-raw exact "$diff_work"'; $G diff --cached --raw -p -z'
t diff.commit-work exact "$diff_work"'; $G diff HEAD'
t diff.worktree exact "$diff_work"'; $G diff'
t diff.files exact "$diff_work"'; $G diff-files'
t diff.files-patch exact "$diff_work"'; $G diff-files --patch-with-raw --abbrev'
t diff.files-q exact "$diff_work"'; $G diff-files -q'
t diff.index exact "$diff_work"'; $G diff-index HEAD'
t diff.index-cached exact "$diff_work"'; $G diff-index --cached HEAD'
t diff.index-path exact "$diff_work"'; $G diff-index --name-status HEAD -- sub top'
t diff.subdir exact "$diff_work"'; cd sub; $G diff HEAD -- . ../top'
t diff.prefix exact "$diff_work"'; $G diff --src-prefix=from/ --dst-prefix=to/ -- sub'
t diff.exit exact "$diff_work"'; $G diff --exit-code'
t diff.quiet exact "$diff_work"'; $G diff --quiet HEAD'
t diff.quiet-clean exact "$diff_commits"'; $G diff --quiet'
t diff.unborn exact 'git init -q; echo first >a; git add a; $G diff --cached'
t diff.ita exact 'git init -q; echo one >a; git add -N a; $G diff --raw -p'
t diff.skip exact 'git init -q; echo one >a; git add a; git update-index --skip-worktree a; echo two >a; $G diff-files'
t diff.assume exact 'git init -q; echo one >a; git add a; git update-index --assume-unchanged a; rm a; $G diff'
t diff.filemode exact 'git init -q; echo x >a; git add a; git config core.filemode false; chmod +x a; $G diff'
t diff.alt-index exact 'git init -q; export GIT_INDEX_FILE=$PWD/idx; echo one >a; git add a; echo two >a; $G diff'
t diff.sha256 exact 'git init -q --object-format=sha256; echo one >a; git add a; git commit -qm first; echo two >a; git add a; $G diff-index --raw --full-index -p --cached HEAD'
t diff.invalid exact 'git init -q; $G diff not-a-rev'
t diff.bad-rev exact 'git init -q; $G diff-tree bad --'
t diff.tree-stdin-pair exact "$diff_commits"'; echo "$(git rev-parse HEAD^^{tree}) $(git rev-parse HEAD^{tree})" | $G diff-tree -r --stdin'
t diff.index-tentative exact 'git init -q; echo x >a; git add a; git commit -qm one; chmod +x a; git add a; chmod -x a; $G diff-index --raw -p HEAD'
t diff.stat exact "$diff_commits"'; $G diff HEAD^ HEAD --stat'
t diff.stats-all exact "$diff_work"'; $G diff --stat --numstat --shortstat --summary --raw -p HEAD'
t diff.stats-zero exact "$diff_commits"'; $G diff --stat --numstat --summary -z HEAD^ HEAD'
t diff.stats-limited exact "$diff_commits"'; $G diff --stat=35,10,3 HEAD^ HEAD'
t diff.stats-binary exact "$diff_commits"'; $G diff-tree -r --stat --summary HEAD -- bin'
t diff.stats-empty exact "$diff_commits"'; $G diff-tree -r --stat --summary HEAD -- empty mode'
t diff.stats-work exact "$diff_work"'; $G diff-files --stat --shortstat'
t diff.summary exact "$diff_commits"'; $G diff-tree --summary HEAD'
t diff.summary-patch exact "$diff_commits"'; $G diff-tree --summary -p HEAD -- top'
t diff.compact exact "$diff_commits"'; $G diff HEAD^ HEAD --compact-summary'
t diff.stats-no-index exact 'mkdir a; seq 100 >a/x; seq 20 150 >a/y; $G diff --no-index --stat=30 --numstat -z a/x a/y'
t diff.stats-null exact 'echo hello >a; $G diff --no-index --stat --numstat /dev/null a'
diff_long='git init -q; n=$(printf "a%.0s" {1..115}); mkdir -p "$n/child"; seq 1000 >"$n/child/file"; seq 800 >"$n/also"; git add .; git commit -qm first; seq 3000 3300 >"$n/child/file"; seq 300 >"$n/also"'
t diff.stats-wide exact "$diff_long"'; COLUMNS=200 $G diff --stat'
t diff.stats-narrow exact "$diff_long"'; COLUMNS=1 $G diff --stat'
t diff.stats-width exact "$diff_long"'; COLUMNS=200 $G diff --stat=40'
t diff.stats-graph exact "$diff_long"'; $G diff --stat --stat-name-width=25 --stat-graph-width=15'
t diff.stats-plumbing exact "$diff_long"'; COLUMNS=45 $G diff-files --stat'
t diff.ellipsis exact "$diff_commits"'; GIT_PRINT_SHA1_ELLIPSIS=yes $G diff-tree -r --abbrev HEAD'
t diff.no-abbrev exact "$diff_commits"'; $G diff --no-abbrev --raw -p HEAD^ HEAD'
t diff.bad-names exact 'git init -q; $G diff --name-only --name-status'
diff_blocks='printf "a\nx\nb\nx\nc\nx\nd\nx\ne\n" >old; printf "c\nx\nd\nx\ne\nx\na\nx\nb\n" >new'
t diff.patience exact "$diff_blocks"'; $G diff --no-index --patience old new'
t diff.histogram exact "$diff_blocks"'; $G diff --no-index --histogram old new'
t diff.algorithm exact "$diff_blocks"'; $G diff --no-index --diff-algorithm=histogram --stat -p old new'
diff_ws='printf "one  \n  two\nthree\r\n" >a; printf "one\n two\nthree\n" >b'
t diff.whitespace exact "$diff_ws"'; $G diff --no-index -w --quiet a b'
t diff.space-change exact "$diff_ws"'; $G diff --no-index -b --stat a b'
t diff.space-eol exact "$diff_ws"'; $G diff --no-index --ignore-space-at-eol a b'
t diff.cr exact "$diff_ws"'; $G diff --no-index --ignore-cr-at-eol a b'
t diff.space-raw exact "$diff_ws"'; $G diff --no-index --raw -w a b'
t diff.stdin exact 'echo hi >a; echo bye | $G diff --no-index a -'
t diff.no-index-sha256 exact 'git init -q --object-format=sha256; echo a >a; echo b >b; $G diff --no-index --full-index a b'
t diff.stale exact 'git init -q; echo x >a; git add a; touch -t 200001010000 a; $G diff-files --raw -p'
t diff.stale-clean exact 'git init -q; echo x >a; git add a; touch -t 200001010000 a; $G diff --quiet'
t diff.config exact 'git init -q; seq 10 >a; git add a; sed -i s/5/55/ a; git config diff.noprefix true; git config diff.context 1; git config core.abbrev 10; $G diff'
t diff.opts exact 'git init -q; seq 10 >a; git add a; sed -i s/5/55/ a; GIT_DIFF_OPTS=--unified=0 $G diff-files -p'
t diff.stat-config exact "$diff_long"'; git config diff.statNameWidth 30; git config diff.statGraphWidth 12; $G diff --stat'
