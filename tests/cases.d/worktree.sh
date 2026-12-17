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
