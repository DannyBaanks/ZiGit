# shellcheck shell=bash disable=SC2016
# Git observes the staged contents before a porcelain command can refresh them.
index_state() {
	git update-index --show-index-version &&
	git ls-files -sv &&
	git write-tree &&
	git status --porcelain
}

# For stat data, compare to a second index built *in the same work tree*.
same_files() {
	GIT_INDEX_FILE="$PWD/.git/reference" git update-index --add "$@" &&
	cmp .git/reference .git/index &&
	git ls-files --debug >.git/debug &&
	$G ls-files --debug | cmp .git/debug -
}

index_ext() {
	python3 -I -c 'import sys,hashlib
p=".git/index"
b=open(p,"rb").read()[:-20]+sys.argv[1].encode()+bytes(4)
open(p,"wb").write(b+hashlib.sha1(b).digest())' "$1"
}

t index.add exact 'git init -q && mkdir d && echo one >f && echo two >d/x && chmod +x d/x && ln -s d/x l &&
	$G update-index --add f d/x l && same_files f d/x l && index_state'
t index.sha256-v4 exact 'git init -q --object-format=sha256 && mkdir d && echo a >d/one && echo b >d/only &&
	export GIT_INDEX_VERSION=4 && $G update-index --add d/only d/one && same_files d/only d/one && index_state'
t index.v4-long exact 'history && long=$(printf "%04100d" 1) &&
	$G update-index --index-version=4 --add --cacheinfo 100644,$b1,$long --cacheinfo 100755,$b2,z &&
	git ls-files -s && $G ls-files -s && git update-index --show-index-version'
t index.version exact 'git init -q && touch a && git config index.version 4 && $G update-index --add a &&
	git update-index --show-index-version && $G update-index --verbose --index-version 3 &&
	git update-index --show-index-version && $G update-index --index-version 4 && git update-index --show-index-version'
t index.version-env exact 'git init -q && touch a && git config index.version 4 && GIT_INDEX_VERSION=2 $G update-index --add a && git update-index --show-index-version'
t index.version-bad exact 'git init -q && touch a && GIT_INDEX_VERSION=xxx $G update-index --add a && git update-index --show-index-version'
t index.version-range exact 'git init -q && $G update-index --index-version 5'
t index.git-v4 exact 'git init -q && mkdir q && touch q/abc q/abx q/abxy r &&
	GIT_INDEX_VERSION=4 git add . && $G ls-files --stage && $G update-index --assume-unchanged q/abx && index_state'
t index.git-intent exact 'git init -q && echo hello >f && git add -N f && $G ls-files -sv &&
	$G update-index --index-version 4 && git ls-files --debug && git status --porcelain'
t index.flags exact 'git init -q && touch a b && git add . &&
	$G update-index --assume-unchanged a && $G update-index --skip-worktree b &&
	git update-index --show-index-version && git ls-files -v && $G ls-files -v &&
	$G update-index --no-skip-worktree b && $G update-index --no-assume-unchanged a && index_state'
t index.remove exact 'git init -q && touch a b c && git add . && rm b &&
	$G update-index --remove a b && $G update-index --force-remove c && index_state'
t index.chmod exact 'git init -q && touch a b && chmod +x b && git add . &&
	$G update-index --verbose --chmod=+x a --chmod=-x b && index_state'
t index.filemode exact 'git init -q && touch a b && chmod +x b && git add b && git config core.filemode false &&
	chmod +x a && chmod -x b && echo hi >b && $G update-index --add a b && index_state'
t index.cacheinfo exact 'history && $G update-index --add --cacheinfo 100644 "$b1" a --cacheinfo "100755,$b2,b,b" && index_state'
t index.info-only exact 'git init -q && echo hello >f && $G update-index --add --info-only f && git ls-files -s'
t index.alternate exact 'git init -q && echo a >a && echo b >b && git add a &&
	GIT_INDEX_FILE=other $G update-index --add b && git ls-files -s && GIT_INDEX_FILE=other git ls-files -s'
t index.stages exact 'history && printf "100755 %s 3\tf\n100644 %s 1\tf\n100644 %s 2\tf\n100644 blob %s\tz\n" "$b1" "$b2" "$b1" "$b2" |
	$G update-index --index-info && git ls-files -s && $G ls-files -u --debug &&
	printf "0 %s\tf\n100644 %s\tf\n" "$b1" "$b1" | $G update-index --index-info && git ls-files -s'
t index.info-nul exact 'history && printf "100644 %s\ta\nb\0" "$b1" | $G update-index -z --index-info && git ls-files -s'
t index.info-bad exact 'git init -q && echo bad | $G update-index --index-info'
t index.stdin exact 'git init -q && touch a "two words" && printf "a\0two words\0" | $G update-index --add -z --stdin && git ls-files -s'
t index.quoted exact 'git init -q && touch ñ "two words" "a\"b" "a\\b" "$(printf "n\nn")" "$(printf "a\tb")" && git add . &&
	$G ls-files && $G ls-files -sz && git config core.quotePath false && $G ls-files -s'
t index.subdir exact 'git init -q && mkdir sub && touch a sub/b && git add a && cd sub && $G update-index --add b && $G ls-files -s && git ls-files --full-name'
t index.modified exact 'git init -q && echo a >a && echo b >b && echo c >c && git add . &&
	echo z >a && rm b && $G ls-files --modified && $G ls-files --deleted && $G ls-files -dmt'
t index.others exact 'git init -q && mkdir d && touch a d/b d/cc d-z && git add d/b && ln -s missing link && $G ls-files --others'
t index.refresh exact 'git init -q && echo x >f && git add f && touch f && $G update-index --refresh && echo changed >f && $G update-index --refresh'
t index.really-refresh exact 'git init -q && echo x >f && git add f && git update-index --assume-unchanged f &&
	echo changed >f && $G update-index --really-refresh; echo $?; git ls-files -v'
t index.no-add exact 'git init -q && echo x >f && $G update-index f'
t index.missing exact 'git init -q && $G update-index --add missing'
t index.directory exact 'git init -q && mkdir d && $G update-index --add d'
t index.symlink-parent exact 'git init -q && mkdir d && touch d/f && ln -s d l && $G update-index --add l/f'
t index.ignored exact 'git init -q && $G update-index --add .git/HEAD'
t index.invalid exact 'history && $G update-index --add --cacheinfo 100644,$b1,.Git/x'
t index.traversal exact 'history && $G update-index --add --cacheinfo 100644,$b1,../x'
t index.df exact 'history && git update-index --add --cacheinfo 100644,$b1,a && $G update-index --add --cacheinfo 100644,$b2,a/b'
t index.replace exact 'history && git update-index --add --cacheinfo 100644,$b1,a/b && $G update-index --add --replace --cacheinfo 100644,$b2,a && git ls-files -s'
t index.null exact 'git init -q && $G update-index --add --cacheinfo 100644,$(printf "%040d" 0),bad'
t index.transaction exact 'git init -q && touch a && git add a && cp .git/index pre && echo changed >a &&
	$G update-index a missing; echo $?; cmp pre .git/index && git ls-files -s'
t index.lock exact 'git init -q && echo hello >f && touch .git/index.lock && $G update-index --add f'
t index.optional exact 'git init -q && touch f && git add f && index_ext ABCD && $G ls-files'
t index.required exact 'git init -q && touch f && git add f && index_ext abcd && $G ls-files'
t index.short exact 'git init -q && touch .git/index && $G ls-files'
# Git verifies checksums in fsck. Ordinary readers often skip verification.
t index.checksum exact 'git init -q && touch f && git add f && git commit -qm f && flip .git/index -1 &&
	if [ "$G" = git ]; then git fsck --no-progress; else $G ls-files; fi'

# Compare the entire TREE payload and trailer by generating a reference in
# the same sandbox. No stat normalization is needed for read-tree.
compare_tree_index() {
	GIT_INDEX_FILE=.git/expected git read-tree "$1" && cmp .git/index .git/expected
}
t index.write-empty exact 'git init -q && $G write-tree && git write-tree'
t index.write-tree exact 'git init -q && mkdir -p abc/d z && touch abc/d/f abc/y abc.x z/x zzz && echo foo >a &&
	git add . && cp .git/index .git/ref && $G write-tree && GIT_INDEX_FILE=.git/ref git write-tree &&
	cmp .git/index .git/ref && $G write-tree --prefix=abc/d/ && git write-tree'
t index.write-sha256 exact 'git init -q --object-format=sha256 && mkdir -p sub/d && touch sub/d/z sub.a && git add . &&
	$G write-tree && $G write-tree --prefix=sub/ && git write-tree'
t index.tree-invalidate exact 'git init -q && mkdir a b && touch a/f b/g && git add . && git write-tree &&
	echo hi >b/g && cp .git/index .git/ref && $G update-index b/g && GIT_INDEX_FILE=.git/ref git update-index b/g &&
	cmp .git/index .git/ref && $G write-tree && GIT_INDEX_FILE=.git/ref git write-tree && cmp .git/index .git/ref'
t index.write-intent exact 'git init -q && touch a && echo hi >b && git add a && git add -N b && $G write-tree && git write-tree'
t index.write-unmerged exact 'history && printf "100644 %s 1\tf\n100755 %s 2\tf\n" "$b1" "$b2" | git update-index --index-info && $G write-tree'
t index.write-absent exact 'git init -q && git update-index --add --cacheinfo 100644,$(printf "%040d" 1),d/f && $G write-tree'
t index.write-missing-ok exact 'git init -q && git update-index --add --cacheinfo 100644,$(printf "%040d" 1),d/f &&
	$G write-tree --missing-ok && $G write-tree && git write-tree'
t index.write-gitlink exact 'git init -q && git update-index --add --cacheinfo 160000,$(printf "%040d" 1),module && $G write-tree && git write-tree'
t index.write-prefix-bad exact 'git init -q && touch a && git add . && $G write-tree --prefix=no/'
t index.read-empty exact 'git init -q && touch a && git add . && $G read-tree --empty && compare_tree_index --empty && git ls-files && git write-tree'
t index.read-tree exact 'history && $G read-tree "$tr1" && compare_tree_index "$tr1" && git ls-files --debug && git write-tree && git status --porcelain'
t index.read-sha256 exact 'history . sha256 && GIT_INDEX_VERSION=4 $G read-tree "$tr1" &&
	GIT_INDEX_VERSION=4 compare_tree_index "$tr1" && git ls-files -s && $G write-tree'
t index.read-short exact 'history && git add hello.txt && $G read-tree "${tr1:0:8}" && git ls-files -s && git write-tree'
t index.read-commit exact 'history && $G read-tree "$c1" && git ls-files -s && $G read-tree "$tg" && git write-tree'
t index.read-prefix exact 'history && git add hello.txt && cp .git/index .git/ref && $G read-tree --prefix=dir/ "$tr1" &&
	GIT_INDEX_FILE=.git/ref git read-tree --prefix=dir/ "$tr1" && cmp .git/index .git/ref && git ls-files -s &&
	$G write-tree --prefix=dir/sub/ && git write-tree'
t index.read-overlap exact 'history && git read-tree --prefix=dir/ "$tr1" && $G read-tree --prefix=dir/ "$tr1"'
t index.read-invalid exact 'history && $G read-tree --prefix=.git/ "$tr1"'
t index.read-blob exact 'history && $G read-tree "$b1"'
t index.read-bad exact 'git init -q && $G read-tree deadbeef'

t index.ntfs-alias exact 'history && $G update-index --add --cacheinfo 100644,$b1,git~1/config'
t index.git-suffix exact 'history && $G update-index --add --cacheinfo 100644,$b1,sub/.GIT./x'
t index.read-absolute exact 'history && $G read-tree --prefix=/dir/ "$tr1"'
t index.assume-missing exact 'git init -q && touch a && git add a && git update-index --assume-unchanged a && rm a &&
	$G ls-files -dmt && $G update-index --remove a && git ls-files -s'
t index.relative exact 'git init -q && mkdir -p sub/d && touch a sub/f && git add . && cd sub/d && $G ls-files ../../a ../f'
t index.symlinks-false exact 'history && git config core.symlinks false && git update-index --add --cacheinfo 120000,$b1,f &&
	echo new >f && $G update-index f && git ls-files -s && $G ls-files -m'
t index.fifo exact 'git init -q && mkfifo pipe && timeout 2 "$G" update-index --add pipe'
t index.quoted-info exact 'history && printf "100644 %s\t\"line\\\\nwith\\\\t\\\\303\\\\261\"\n" "$b1" | $G update-index --index-info &&
	git ls-files -s && $G ls-files -s'

# rev-parse reads `:path` and `:N:path` from the index (GIT_INDEX_FILE included).
t index.rev-parse-path exact 'git init -q && echo hi >f && mkdir d && echo x >d/y && git add f d/y &&
	$G rev-parse :f :0:f :d/y && $G rev-parse --verify :d/y && cp .git/index alt && git rm -q --cached f &&
	GIT_INDEX_FILE=alt $G rev-parse :f'
t index.rev-parse-stage exact 'git init -q && b=$(echo b | git hash-object -w --stdin) &&
	printf "100644 %s 1\tc\n100644 %s 2\tc\n" $b $b | git update-index --index-info && $G rev-parse :1:c :2:c && $G rev-parse :c'
t index.rev-parse-missing exact 'git init -q && echo x >disk && echo y >f && git add f; $G rev-parse :nope; $G rev-parse :disk; $G rev-parse --verify -q :nope'
