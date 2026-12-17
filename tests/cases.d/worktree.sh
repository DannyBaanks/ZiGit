# F3 worktree porcelain. Use Git for fixtures and to inspect the result.
t worktree.ignore-nested exact '
 git init -q; mkdir -p a/b x
 printf "/root\n*.obj\n**/cache/**\na/**/log?.[ch]\n" >.gitignore
 printf "!keep.obj\n/b/*.tmp\n" >a/.gitignore
 printf "keep.obj\n" >a/b/.gitignore
 $G check-ignore -vn root x/root a/keep.obj a/b/keep.obj a/b/x.tmp a/log1.c a/b/logx.h a/b/log22.c cache/one a/cache/x/y'
t worktree.ignore-blocked exact '
 git init -q; mkdir dir; printf "dir/\n!dir/ok\n" >.gitignore
 echo "!ok" >dir/.gitignore; $G check-ignore -v dir dir/ok dir/.gitignore'
t worktree.ignore-escapes exact '
 git init -q; printf "#comment\n\n\\\\!a\n\\\\#b\na\\\\*b\nspace\\\\ \ntrim   \n" >.gitignore
 $G check-ignore -nv "!a" "#b" "a*b" axb "space " trim'
t worktree.ignore-sources exact '
 git init -q; printf "*\n" >global; git config core.excludesfile global
 echo "!a" >.git/info/exclude; echo "!b" >.gitignore
 mkdir sub; cd sub; $G check-ignore -vn a b c ../c'
t worktree.ignore-xdg exact '
 git init -q; export XDG_CONFIG_HOME=$PWD/xdg; mkdir -p xdg/git
 echo "*.o" >xdg/git/ignore; $G check-ignore -v file.o'
t worktree.ignore-global exact '
 git init -q; echo "*.o" >rules
 GIT_CONFIG_GLOBAL=$PWD/userconfig git config --global core.excludesFile "$PWD/rules"
 GIT_CONFIG_GLOBAL=$PWD/userconfig $G check-ignore -v file.o'
t worktree.ignore-tracked exact '
 git init -q; touch f; git add f; echo f >.gitignore
 $G check-ignore -nv f; echo $?; $G check-ignore --no-index -v f'
t worktree.ignore-stdin exact '
 git init -q; printf "*.log\n!a.log\n" >.gitignore
 printf "file.log\na.log\nother\n\"x\\\\ty.log\"\n" | $G check-ignore --stdin -vn'
t worktree.ignore-zero exact '
 git init -q; echo "*.c" >.gitignore
 printf "a\nb.c\0x\0" | $G check-ignore --stdin -zvn'
t worktree.ignore-negative exact '
 git init -q; printf "*\n!ok\n" >.gitignore; $G check-ignore -v ok; echo $?; $G check-ignore ok'
t worktree.ignore-symlink exact '
 git init -q; mkdir d; ln -s d l; $G check-ignore l/a'
t worktree.ignore-usage exact '
 git init -q; $G check-ignore -n x; $G check-ignore -q a b; $G check-ignore -z foo; $G check-ignore --stdin x'
t worktree.ignore-needs-worktree exact '
 git init -q; cd .git; $G check-ignore foo'
t worktree.ignore-stream exact '
 git init -q; echo one >.gitignore
 coproc CHECK { "$G" check-ignore -vn --stdin; }
 echo one >&"${CHECK[1]}"; read -r -t 3 line <&"${CHECK[0]}"; echo "$line"
 echo two >&"${CHECK[1]}"; read -r -t 3 line <&"${CHECK[0]}"; echo "$line"'

t worktree.add-dirs exact '
 git init -q; mkdir -p d/e; touch root d/one d/e/two d/skip
 echo skip >d/.gitignore; $G add -v d; git ls-files -s'
t worktree.add-dot exact '
 git init -q; mkdir sub; touch top sub/leaf; cd sub; $G add .; git ls-files --full-name -s; cd ..; git ls-files -s'
t worktree.add-all exact '
 git init -q; mkdir d; touch a d/b; git add .; rm a; echo hi >d/b; touch c
 cd d; $G add --all --verbose; cd ..; git ls-files -s'
t worktree.add-update exact '
 git init -q; touch a b; git add .; rm a; echo x >b; touch c; $G add -uv; git ls-files -s'
t worktree.add-deleted exact '
 git init -q; touch f; git add f; rm f; $G add -v f; git ls-files'
t worktree.add-dry exact '
 git init -q; touch old; git add old; rm old; echo x >new; $G add --dry-run -A; git ls-files -s'
t worktree.add-noargs exact 'git init -q; $G add'
t worktree.add-missing exact 'git init -q; touch a; $G add a missing'
t worktree.add-conflict-options exact 'git init -q; $G add -uA'
t worktree.add-ignored exact '
 git init -q; mkdir d; touch d/file a; echo d/ >.gitignore; $G add -v d/file a; echo $?; git ls-files'
t worktree.add-advice exact '
 git init -q; echo "*.o" >.gitignore; touch a.o; git config advice.addIgnoredFile false; $G add a.o'
t worktree.add-force exact '
 git init -q; mkdir d; echo d/ >.gitignore; touch d/f; $G add -fv d; git ls-files -s'
t worktree.add-tracked-ignored exact '
 git init -q; touch f; git add f; echo f >.gitignore; echo new >f; $G add -v f; git ls-files -s'
t worktree.add-chmod exact '
 git init -q; touch a; $G add --chmod=+x a; git ls-files -s; test ! -x a; $G add --chmod=-x a; git ls-files -s'
t worktree.add-chmod-link exact '
 git init -q; touch a; ln -s a l; $G add --chmod=+x .; echo $?; git ls-files -s'
t worktree.add-chmod-error exact 'git init -q; $G add --chmod=bad .'
t worktree.add-modes exact '
 git init -q; echo hi >x; chmod +x x; ln -s x link; $G add -v .; git ls-files -s; git cat-file -p :link'
t worktree.add-filemode exact '
 git init -q; touch a b; chmod +x a b; git add a; chmod -x a; git config core.filemode false
 echo new >a; $G add .; git ls-files -s'
t worktree.add-symlinks exact '
 git init -q; ln -s x link; git add link; git config core.symlinks false; rm link
 echo value >link; $G add link; git ls-files -s; git cat-file -p :link'
t worktree.add-link-parent exact 'git init -q; mkdir d; touch d/f; ln -s d l; $G add l/f'
t worktree.add-intent exact '
 git init -q; echo text >f; $G add --intent-to-add -v f; git ls-files --debug -s; git status --short'
t worktree.add-ignore-errors exact '
 git init -q; touch a b; chmod 000 a; $G add --ignore-errors -v .; echo $?; git ls-files -s'
t worktree.add-config-errors exact '
 git init -q; git config add.ignore-errors true; touch a b; chmod 000 a; $G add -v .; echo $?; git ls-files -s'
t worktree.add-atomic exact '
 git init -q; touch a b; chmod 000 b; $G add .; echo $?; git ls-files; test ! -e .git/index.lock'
t worktree.add-lock exact 'git init -q; touch a .git/index.lock; $G add a'
t worktree.add-sha256 exact '
 git init -q --object-format=sha256; echo content >file; GIT_INDEX_VERSION=4 $G add file; git ls-files -s; git update-index --show-index-version'
t worktree.add-bytewise exact '
 git init -q; touch a b; echo text >x; git add a; git write-tree; cp .git/index other
 GIT_INDEX_FILE=other git add b x; $G add b x; cmp .git/index other; git ls-files -s'
t worktree.add-conflict-stage exact '
 git init -q; o=$(echo initial | git hash-object -w --stdin)
 printf "100644 %s 1\tfile\n100755 %s 2\tfile\n" "$o" "$o" | git update-index --index-info
 git config core.filemode false; echo conflict >file; $G add file; git ls-files -s'

t worktree.rm-clean exact '
 git init -q; mkdir -p d/e; touch d/e/f; git add .; git commit -qm base
 $G rm d/e/f; test ! -d d && echo pruned; git ls-files'
t worktree.rm-cached exact '
 git init -q; echo file >f; git add f; $G rm --cached f; cat f; git ls-files'
t worktree.rm-keep-local exact '
 git init -q; echo old >f; git add f; git commit -qm base; echo edit >f; $G rm --cached f; cat f; git ls-files'
t worktree.rm-local exact '
 git init -q; touch a b; git add .; git commit -qm base; echo edit >b; $G rm a b; echo $?; ls; git ls-files'
t worktree.rm-staged exact 'git init -q; touch a b; git add .; $G rm a b'
t worktree.rm-both exact '
 git init -q; touch f; git add f; git commit -qm base; echo staged >f; git add f; echo edit >f; $G rm --cached f'
t worktree.rm-grouped exact '
 git init -q; touch a; git add a; git commit -qm base; touch b c; git add b c; echo x >a; echo y >b; $G rm -r .'
t worktree.rm-nohint exact 'git init -q; git config advice.rmHints false; touch f; git add f; $G rm f'
t worktree.rm-dry exact '
 git init -q; mkdir d; touch d/f; git add .; $G rm -nrf d; ls d; git ls-files'
t worktree.rm-force exact '
 git init -q; mkdir d; touch d/a d/b; git add .; echo new >d/b; touch d/c; $G rm -rf d; ls d; git ls-files'
t worktree.rm-quiet exact 'git init -q; touch f; git add f; $G rm -qf f; ls; git ls-files'
t worktree.rm-recursive exact 'git init -q; mkdir d; touch d/file; git add .; $G rm -f d/'
t worktree.rm-noargs exact 'git init -q; $G rm'
t worktree.rm-missing exact 'git init -q; $G rm missing'
t worktree.rm-ignore-unmatch exact 'git init -q; touch f; git add f; $G rm -f --ignore-unmatch missing f; git ls-files'
t worktree.rm-missing-staged exact 'git init -q; touch f; git add f; rm f; $G rm f; git ls-files'
t worktree.rm-intent exact 'git init -q; echo x >f; git add -N f; $G rm --cached f; cat f; git ls-files'
t worktree.rm-parent-link exact '
 git init -q; mkdir d other; touch d/f other/f; git add d; rm d/f; rmdir d; ln -s other d; $G rm d/f; ls other; git ls-files'
t worktree.rm-became-dir exact '
 git init -q; touch f; git add f; rm f; mkdir f; touch f/child; $G rm f; echo $?; ls f; git ls-files'
t worktree.rm-lock exact 'git init -q; touch f; git add f; touch .git/index.lock; $G rm -f f; echo $?; ls; git ls-files'

t worktree.status-empty exact 'git init -q; $G status; $G status -sb; $G status --porcelain=v2 --branch'
t worktree.status-unborn exact '
 git init -q -b next; echo hi >file; git add file; echo new >file; touch other; $G status; $G status -sb; $G status --porcelain=v2 -b'
t worktree.status-clean exact '
 git init -q; touch x; git add x; git commit -qm base; $G status; $G status -uno; $G status -sb'
t worktree.status-mixed exact '
 git init -q; touch a b c; git add .; git commit -qm base; git rm -q a; echo first >b; echo new >d; git add b d
 echo second >b; rm c; touch other; $G status; $G status --porcelain; $G status --porcelain=v2 -b'
t worktree.status-intent exact '
 git init -q; echo x >a; echo x >b; git add -N a b; rm b; $G status --porcelain=v2; $G status; $G status -s'
t worktree.status-ignored exact '
 git init -q; mkdir -p dir/sub mixed only; touch dir/sub/a mixed/hi mixed/foo.o only/foo.o
 printf "*.o\ndir/\n" >.gitignore; $G status --ignored; $G status -s --ignored -uall; $G status --porcelain=v2 --ignored=matching'
t worktree.status-untracked exact '
 git init -q; mkdir -p a/b c; touch a/b/file c/f; $G status --untracked-files=no; $G status --short --untracked-files=normal; $G status --porcelain --untracked-files=all'
t worktree.status-filter exact '
 git init -q; mkdir d; touch a d/f d/g; git add a d/f; $G status -s -- d; $G status --porcelain=v2 -- d/f'
t worktree.status-subdir exact '
 git init -q; mkdir -p d/a other; touch top d/a/file other/c; git add top; cd d; $G status; $G status -sb; $G status --porcelain=v1; $G status -sz'
t worktree.status-quote exact '
 git init -q; touch "a b" "ñ" "$(printf "tab\tname")"; git add "a b"; $G status; $G status -s; $G status --porcelain=v2; git config core.quotePath false; $G status --porcelain'
t worktree.status-zero exact '
 git init -q; touch "one two" "$(printf "a\nb")"; git add "one two"; $G status -zb; $G status --porcelain=v2 -b -z'
t worktree.status-symlink exact '
 git init -q; touch f; ln -s a l; git add .; git commit -qm base; rm f l; ln -s hi f; ln -s b l
 $G status; $G status --porcelain=v2; git add f; $G status --short'
t worktree.status-modes exact '
 git init -q; touch f; git add f; git commit -qm base; chmod +x f; $G status --porcelain=v2; git config core.filemode false; $G status'
t worktree.status-detached exact '
 git init -q; touch a; git add .; git commit -qm base; git checkout -q --detach; $G status; $G status -sb; $G status --porcelain=v2 -b'
t worktree.status-tag exact '
 git init -q; touch a; git add .; git commit -qm base; git tag start; git checkout -q start; $G status; git commit -qm next --allow-empty; $G status'
t worktree.status-track exact '
 git init -q; touch a; git add .; git commit -qm base; git branch up; git branch --set-upstream-to=up >/dev/null
 $G status; $G status -sb; git commit --allow-empty -qm ahead; $G status --porcelain=v2 -b; $G status -sb; $G status'
t worktree.status-diverge exact '
 git init -q; git commit --allow-empty -qm base; git checkout -qb other; git commit --allow-empty -qm ahead
 git checkout -q master; git commit --allow-empty -qm behind; git branch --set-upstream-to=other >/dev/null
 $G status; $G status -sb; $G status --porcelain=v2 --branch; $G status --porcelain=v2 -b --no-ahead-behind'
t worktree.status-upstream-gone exact '
 git init -q; git commit --allow-empty -qm base; git config branch.master.remote .; git config branch.master.merge refs/heads/gone
 $G status; $G status -sb; $G status --porcelain=v2 -b'
t worktree.status-unmerged exact '
 git init -q; echo base >a; git add a; git commit -qm base; git checkout -qb other; echo theirs >a; git commit -qam other
 git checkout -q master; echo ours >a; git commit -qam main; git merge other >/dev/null; $G status; $G status -s; $G status --porcelain=v2'
t worktree.status-hints exact '
 git init -q; git config advice.statusHints false; $G status; touch a; $G status; git add a; $G status; $G status -uno'
t worktree.status-config exact '
 git init -q; touch a; git config status.short true; git config status.branch true; $G status; $G status --porcelain; $G status --no-short'
t worktree.status-stash exact '
 git init -q; echo text >a; git add .; git commit -qm base; echo other >a; git stash -q; $G status --show-stash; $G status --porcelain=v2 --branch --show-stash'
t worktree.status-invalid exact '
 git init -q; $G status --ignored=bad; $G status --untracked-files=weird; $G status --porcelain=bogus; $G status --long -z'
t worktree.status-refresh exact '
 git init -q; echo one >a; git add a; git commit -qm base; touch -d @1000000000 a
 cp .git/index snapshot; $G status -uno; cmp -s .git/index snapshot; echo $?; cp .git/index refreshed
 git status -uno >/dev/null; cmp refreshed .git/index'
t worktree.status-lock exact '
 git init -q; echo one >a; git add a; git commit -qm base; touch -d @1000000000 a
 cp .git/index snapshot; echo held >.git/index.lock; $G status -uno; cmp .git/index snapshot; cat .git/index.lock'
t worktree.status-optional exact '
 git init -q; echo one >a; git add a; touch -d @1000000000 a; cp .git/index snapshot
 GIT_OPTIONAL_LOCKS=0 $G status -uno; cmp .git/index snapshot; test ! -e .git/index.lock'
t worktree.status-racy-clean exact '
 git init -q; echo clean >a; git add a; git commit -qm base; touch -d @1000000000 .git/index
 $G status -uno; test "$(stat -c %Y .git/index)" != 1000000000 && echo refreshed'
t worktree.status-racy-dirty exact '
 git init -q; git config core.trustctime false; echo one >a; touch -d @1000000000.100 a; git add a; git commit -qm base
 echo two >a; touch -d @1000000000.100 a; touch -d @1000000000.900 .git/index
 $G status --short; git ls-files --debug | grep size; $G status --short; git status --short'
t worktree.status-stat-hit exact '
 git init -q; git config core.trustctime false; echo one >a; touch -d @1000000000 a; git add a; git commit -qm base
 echo two >a; touch -d @1000000000 a; $G status'
t worktree.status-sha256 exact '
 git init -q --object-format=sha256; echo a >a; git add a; git commit -qm base; rm a; touch b; git add b; $G status --porcelain=v2 --branch'

t worktree.ls-verify exact '
 git init -q; touch a; git add a; $G ls-files --error-unmatch a missing'
t worktree.add-refresh exact '
 git init -q; echo x >a; echo y >b; git add a b; touch -d @1000000000 a b
 $G add --refresh a; git diff-files --name-only; git ls-files -s'
t worktree.add-refresh-missing exact 'git init -q; touch a; $G add --refresh a'
t worktree.add-ignore-missing exact '
 git init -q; echo missing >.gitignore; touch a; $G add -n --ignore-missing a missing'
t worktree.add-ignore-missing-error exact 'git init -q; $G add --ignore-missing a'
t worktree.read-head-refresh exact '
 git init -q; echo base >file; git add file; git commit -qm base; echo modified >file; git add file
 $G read-tree HEAD; git ls-files -s; git diff-files --name-only'
t worktree.ignore-classes exact '
 git init -q; printf "a[[:digit:]]\nb[![:alpha:]]\nc[[:space:]]x\nd[[:xdigit:]z]\n" >.gitignore
 $G check-ignore -vn a1 az b2 bA "c x" da dz d0 dg'
t worktree.ignore-case exact '
 git init -q; git config core.ignorecase true; printf "Foo/*.TXT\nbar[[:upper:]]\n" >.gitignore
 $G check-ignore -vn foo/name.txt barx barX'
t worktree.add-literal exact '
 git init -q; touch "a*" ab ":f"; $G add -v ":(literal)a*"; GIT_LITERAL_PATHSPECS=1 $G add -v ":f"; git ls-files'
t worktree.rm-literal exact '
 git init -q; touch "a*" ab ":f"; git add .; $G rm -f ":(literal)a*"; GIT_LITERAL_PATHSPECS=1 $G rm -f ":f"; ls; git ls-files'
