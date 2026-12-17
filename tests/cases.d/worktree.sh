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
