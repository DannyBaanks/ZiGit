# F1 gate cases. Sourced by diff.sh; `$G` is git or zigit, plain `git` is always the oracle.
# shellcheck shell=bash disable=SC2016

# Deterministic incompressible bytes: bytes SEED COUNT
bytes() { python3 -I -c 'import random,sys; sys.stdout.buffer.write(random.Random(int(sys.argv[1])).randbytes(int(sys.argv[2])))' "$1" "$2"; }
allbytes() { python3 -I -c 'import sys; sys.stdout.buffer.write(bytes(range(256)) * 3)'; }
# Writes a loose object file with arbitrary inflated content: rawobj PATH CONTENT-PRINTF-FORMAT
rawobj() { mkdir -p "$(dirname "$1")"; python3 -I -c 'import sys,zlib; open(sys.argv[1],"wb").write(zlib.compress(sys.argv[2].encode("latin-1").decode("unicode_escape").encode("latin-1")))' "$1" "$2"; }
# Flips the low bit of one byte of a file (negative offsets count from the end): flip PATH OFFSET
flip() { chmod u+w "$1"; python3 -I -c 'import sys; p,o=sys.argv[1],int(sys.argv[2]); b=bytearray(open(p,"rb").read()); b[o]^=1; open(p,"wb").write(b)' "$1" "$2"; }
objpath() { local o; o=$(cd "$1" && git rev-parse --git-path objects); echo "$o/${2:0:2}/${2:2}"; }

# A small history built by git: blob, nested tree, two commits, annotated tag.
history() {
	git init -q "${1:-.}" ${2:+--object-format=$2}
	cd "${1:-.}" || return
	printf 'hello\n' >hello.txt
	b1=$(git hash-object -w hello.txt)
	b2=$(printf 'ñandú 🦤\n' | git hash-object -w --stdin)
	sub=$(printf '100644 blob %s\tinner.txt\n' "$b2" | git mktree)
	tr1=$(printf '100644 blob %s\thello.txt\n040000 tree %s\tsub\n100755 blob %s\trun.sh\n' "$b1" "$sub" "$b2" | git mktree)
	c1=$(git commit-tree "$tr1" -m first)
	c2=$(git commit-tree "$tr1" -p "$c1" -m second -m 'second paragraph')
	tg=$(printf 'object %s\ntype commit\ntag v1\ntagger T <t@example.com> 1112911993 +0000\n\nrelease\n' "$c2" | git mktag)
	cd - >/dev/null || return
}

# Deterministic ambiguous-prefix fixture: two objects whose names collide on the first four
# hex digits. Found once by birthday search (a few hundred candidates); the numbers are fixed
# here so the suite never searches at run time.
#   blobs, SHA-1    N=183 -> b2e7079e...  N=387 -> b2e71262...  share b2e7, split at b2e70 / b2e71
#   blobs, SHA-256  N=26  -> a1deea7c...  N=167 -> a1de8fb2...  share a1de, split at a1dee / a1de8
#   commits, SHA-1  msg-206 -> ba7a90ee...  msg-486 -> ba7a83c1...  share ba7a, split at ba7a9 / ba7a8
ambig() { for n in "$@"; do printf "zigit-$n\n" | git hash-object -w --stdin >/dev/null; done; }
ambigcommit() {
	local empty=4b825dc642cb6eb9a060e54bf8d69288fbee4904 n
	for n in "$@"; do
		printf 'tree %s\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nmsg-%s\n' "$empty" "$n" |
			git hash-object -w -t commit --stdin >/dev/null
	done
}

# ---------------------------------------------------------------- init
t init.plain exact '$G init r'
t init.cwd exact 'mkdir r && cd r && $G init'
t init.quiet exact '$G init -q r'
t init.nested-dir exact '$G init a/b/c'
t init.bare exact '$G init --bare b.git'
t init.sha256 exact '$G init --object-format=sha256 r'
t init.sha256-bare exact '$G init --bare --object-format sha256 b.git'
t init.branch exact '$G init -b main r && $G init --initial-branch=trunk s'
t init.reinit exact '$G init -q r && $G init r'
t init.reinit-keeps-config exact 'git init -q r && git -C r config user.name keep && $G init r'
t init.reinit-other-hash exit '$G init -q r && $G init --object-format=sha256 r'
t init.bad-format exit '$G init --object-format=md5 r'
t init.then-git-works exact '$G init -q r && cd r && echo x >f && git add f && git commit -qm m && git fsck --full --strict && git log --format=%H%n%T'
t init.sha256-then-git-works exact '$G init -q --object-format=sha256 r && cd r && echo x >f && git add f && git commit -qm m && git fsck --full --strict && git rev-parse HEAD'

# ---------------------------------------------------------------- hash-object (no repository)
t hash.stdin-empty exact 'printf "" | $G hash-object --stdin'
t hash.stdin-text exact 'printf "hello\n" | $G hash-object --stdin'
t hash.repeated-stdin exit 'echo example | $G hash-object --stdin --stdin'
t hash.no-trailing-newline exact 'printf "hello" | $G hash-object --stdin'
t hash.files exact 'printf a >a; printf b >b; allbytes >bin; $G hash-object a b bin'
t hash.unicode exact 'printf "ñandú 🦤\n" >"ñ 🦤.txt"; $G hash-object "ñ 🦤.txt"'
t hash.nul-and-crlf exact 'printf "a\0b\r\nc\r\n" >f; $G hash-object f'
t hash.stdin-and-files exact 'printf a >a; printf s | $G hash-object a --stdin'
t hash.dashdash exact 'printf a >-w; $G hash-object -- -w'
t hash.sizes exact 'for n in 0 1 2 255 256 4095 4096 4097 32767 32768 32769 65535 65536 65537 1048577; do bytes $n $n >f$n; $G hash-object f$n; done'
t hash.compressible-big exact 'yes zigit | head -c 3000000 >big; $G hash-object big'
t hash.type-tree-empty exact 'printf "" | $G hash-object -t tree --stdin'
t hash.type-commit exact 'printf "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n" | $G hash-object -t commit --stdin'
t hash.type-tag exact 'printf "object 4b825dc642cb6eb9a060e54bf8d69288fbee4904\ntype tree\ntag t\ntagger A <a@b> 1 +0000\n\nm\n" | $G hash-object -t tag --stdin'
t hash.bad-type exit 'echo hi | $G hash-object -t bogus --stdin'
t hash.malformed-commit exit 'echo garbage | $G hash-object -t commit --stdin'
t hash.malformed-tree exact 'echo garbage | $G hash-object -t tree --stdin'
t hash.tree-invalid-mode exact 'printf "9100644 \0abcdefghijklmnopqrst" | $G hash-object -t tree --stdin'
t hash.tree-empty-name exact 'printf "100644 \0abcdefghijklmnopqrst" | $G hash-object -t tree --stdin'
t hash.tree-duplicate exact 'printf "100644 file\0abcdefghijklmnopqrst%.0s" a b | $G hash-object -t tree --stdin'
t hash.malformed-tag exit 'echo garbage | $G hash-object -t tag --stdin'
t hash.tree-unsorted exit 'python3 -I -c "import sys; b=bytes.fromhex(\"e69de29bb2d1d6434b8b29ae775ad8c2e48c5391\"); sys.stdout.buffer.write(b\"100644 b\0\"+b+b\"100644 a\0\"+b)" | $G hash-object -t tree --stdin'
t hash.tree-zero-padded-mode exit 'python3 -I -c "import sys; sys.stdout.buffer.write(b\"040000 a\0\"+bytes.fromhex(\"4b825dc642cb6eb9a060e54bf8d69288fbee4904\"))" | $G hash-object -t tree --stdin'
t hash.literally-malformed exact 'echo garbage | $G hash-object -t commit --literally --stdin'
t hash.literally-long-type exact 'echo example | $G hash-object -t "$(printf %01500d 1)" --literally --stdin'
t write.literally-unknown exact 'git init -q r && cd r && o=$(printf bogus | $G hash-object -t bogus --literally -w --stdin) && echo "$o" && git cat-file -t --allow-unknown-type "$o"'
t write.nested-bare exact 'git init -q r && cd r && git init -q --bare b.git && cd b.git && o=$(echo other | $G hash-object -w --stdin) && git cat-file -s "$o" && $G cat-file -t "$o"'
t hash.missing-file exact '$G hash-object nofile'

# ---------------------------------------------------------------- hash-object -w (zigit writes, git reads)
t write.blob exact 'git init -q r && cd r && printf "hello\n" >f && $G hash-object -w f && git cat-file -p $(git hash-object f) && git fsck --full --strict'
t write.idempotent exact 'git init -q r && cd r && printf x >f && $G hash-object -w f && $G hash-object -w f && git fsck --full --strict'
t write.sizes exact 'git init -q r && cd r && for n in 0 1 32768 65537 1048577; do bytes $n $n >f$n; $G hash-object -w f$n; done; git fsck --full --strict && git cat-file --batch-check --batch-all-objects'
t write.all-types exact 'git init -q r && cd r && t=$(printf "" | $G hash-object -w -t tree --stdin) && c=$(printf "tree $t\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nm\n" | $G hash-object -w -t commit --stdin) && printf "object $c\ntype commit\ntag v\ntagger A <a@b> 1 +0000\n\nm\n" | $G hash-object -w -t tag --stdin && git fsck --full --strict && git cat-file --batch-check --batch-all-objects'
t write.sha256 exact 'git init -q --object-format=sha256 r && cd r && bytes 7 70000 >f && $G hash-object -w f && git fsck --full --strict && git cat-file -s $(git hash-object f)'
t write.sha256-hash-only exact 'git init -q --object-format=sha256 r && cd r && printf "" | $G hash-object --stdin'
t write.outside-repo exit 'printf x | $G hash-object -w --stdin'
t write.from-subdir exact 'git init -q r && mkdir -p r/a/b && cd r/a/b && printf x | $G hash-object -w --stdin && git fsck --full --strict'
t write.git-dir-env exact 'git init -q r && printf x | GIT_DIR=r/.git $G hash-object -w --stdin && git -C r cat-file -t c1b0730e0133447badcfd47fd144e254807b06e1'
t write.object-is-readonly exact 'git init -q r && cd r && printf x | $G hash-object -w --stdin && stat -c %a .git/objects/c1/b0730e0133447badcfd47fd144e254807b06e1'

# ---------------------------------------------------------------- cat-file (git writes, zigit reads)
t cat.types exact 'history r && cd r && for o in $b1 $tr1 $c1 $c2 $tg; do $G cat-file -t $o; $G cat-file -s $o; done'
t cat.pretty exact 'history r && cd r && for o in $b1 $b2 $sub $tr1 $c1 $c2 $tg; do $G cat-file -p $o; done'
t cat.exists exact 'history r && cd r && $G cat-file -e $b1 && echo yes'
t cat.typed-raw exact 'history r && cd r && $G cat-file blob $b1 && $G cat-file tree $tr1 | od -c && $G cat-file commit $c2 && $G cat-file tag $tg'
t cat.typed-peel exact 'history r && cd r && $G cat-file tree $c1 | od -c && $G cat-file commit $tg && $G cat-file tree $tg | od -c'
t cat.typed-wrong exact 'history r && cd r && $G cat-file blob $c1'
t cat.typed-unknown exit 'history r && cd r && $G cat-file bogus $b1'
t cat.abbrev exact 'history r && cd r && $G cat-file -t ${b1:0:7} && $G cat-file -p ${c1:0:4}'
t cat.abbrev-missing exact 'history r && cd r && $G cat-file -t ffff'
t cat.ambiguous-prefix exit 'git init -q r && cd r && ambig 183 387 && $G cat-file -t b2e7'
t cat.ambiguous-resolved exact 'git init -q r && cd r && ambig 183 387 && $G cat-file -t b2e70 && $G cat-file -p b2e71'
t cat.ambiguous-upper exit 'git init -q r && cd r && ambig 183 387 && $G cat-file -t B2E7'
t cat.ambiguous-prefix.sha256 exit 'git init -q --object-format=sha256 r && cd r && ambig 26 167 && $G cat-file -t a1de'
t cat.ambiguous-resolved.sha256 exact 'git init -q --object-format=sha256 r && cd r && ambig 26 167 && $G cat-file -t a1dee && $G cat-file -p a1de8'
t cat.missing-t exact 'git init -q r && cd r && $G cat-file -t 0000000000000000000000000000000000000000'
t cat.missing-s exact 'git init -q r && cd r && $G cat-file -s 0000000000000000000000000000000000000000'
t cat.missing-p exact 'git init -q r && cd r && $G cat-file -p 0000000000000000000000000000000000000000'
t cat.missing-e exact 'git init -q r && cd r && $G cat-file -e 0000000000000000000000000000000000000000'
t cat.missing-typed exact 'git init -q r && cd r && $G cat-file blob 0000000000000000000000000000000000000000'
t cat.junk-name exact 'git init -q r && cd r && $G cat-file -t junk; $G cat-file -e junk'
t cat.upper-hex exact 'history r && cd r && $G cat-file -t $(echo $b1 | tr a-f A-F)'
t cat.no-args exit 'git init -q r && cd r && $G cat-file'
t cat.no-object exit 'git init -q r && cd r && $G cat-file -t'
t cat.incompatible-modes exact 'git init -q r && cd r && $G cat-file -e -p'
t cat.too-many-args exact 'git init -q r && cd r && { $G cat-file -t a b 2>&1 | sed -n 1p; exit "${PIPESTATUS[0]}"; }'
t cat.unknown-type-exists exact 'git init -q r && cd r && o=$(printf bogus | git hash-object -t bogus --literally -w --stdin) && $G cat-file -e "$o"'
t cat.unknown-type exact 'git init -q r && cd r && o=$(printf bogus | git hash-object -t bogus --literally -w --stdin) && $G cat-file -s "$o"'
t cat.overlong-header exact 'git init -q r && cd r && o=$(printf bogus | git hash-object -t "$(printf %033d 1)" --literally -w --stdin) && $G cat-file -p "$o"'
t cat.bad-switch exit 'git init -q r && cd r && $G cat-file -x e69de29bb2d1d6434b8b29ae775ad8c2e48c5391'
t cat.outside-repo exit '$G cat-file -t e69de29bb2d1d6434b8b29ae775ad8c2e48c5391'
t cat.sha256 exact 'history r sha256 && cd r && for o in $b1 $tr1 $c2 $tg; do $G cat-file -t $o; $G cat-file -p $o; done'
t cat.sha256-abbrev exact 'history r sha256 && cd r && $G cat-file -s ${tr1:0:10}'
t cat.unicode-and-binary exact 'git init -q r && cd r && allbytes >bin && b=$(git hash-object -w bin) && $G cat-file -p $b | od -c | tail -3'
t cat.big exact 'git init -q r && cd r && bytes 3 2000000 >big && b=$(git hash-object -w big) && $G cat-file -p $b | git hash-object --stdin'

# ---------------------------------------------------------------- corrupt objects
c=c1b0730e0133447badcfd47fd144e254807b06e1
t corrupt.garbage exit "git init -q r && cd r && mkdir -p .git/objects/c1 && printf garbage >.git/objects/c1/${c:2} && \$G cat-file -t $c"
t corrupt.truncated exit "git init -q r && cd r && printf x | git hash-object -w --stdin >/dev/null && f=.git/objects/c1/${c:2} && chmod u+w \$f && head -c 8 \$f >t && cp t \$f && \$G cat-file -p $c"
t corrupt.empty-file exit "git init -q r && cd r && mkdir -p .git/objects/c1 && : >.git/objects/c1/${c:2} && \$G cat-file -t $c"
t corrupt.bad-header-type exit "git init -q r && cd r && rawobj .git/objects/c1/${c:2} 'blub 1\\x00x' && \$G cat-file -p $c"
t corrupt.size-too-big known "git init -q r && cd r && rawobj .git/objects/c1/${c:2} 'blob 5\\x00x' && \$G cat-file -p $c" \
	'git prints the bytes it has and exits 0; zigit rejects a header that claims more bytes than the object holds'
t corrupt.trailing-garbage known "git init -q r && cd r && rawobj .git/objects/c1/${c:2} 'blob 1\\x00xyz' && \$G cat-file -p $c" \
	'git prints every inflated byte and exits 0; zigit rejects content longer than the header says'
# Found by tests/fuzz_git.py: -t/-s/-e inflate only the header (git asks zlib for 32 bytes),
# zlib's header check and adler32 trailer are verified, nothing may follow the zlib stream.
t corrupt.header-only-truncated exact 'git init -q r && cd r && bytes 5 4000 >f && b=$(git hash-object -w f) && p=$(objpath . $b) && chmod u+w $p && head -c 2000 $p >t && cp t $p && $G cat-file -t $b && $G cat-file -s $b && $G cat-file -e $b'
t corrupt.header-only-size-lie exact "git init -q r && cd r && rawobj .git/objects/c1/${c:2} 'blob 5\\x00x' && \$G cat-file -t $c && \$G cat-file -s $c"
t corrupt.zlib-fcheck exit 'git init -q r && cd r && b=$(printf "hello\n" | git hash-object -w --stdin) && flip $(objpath . $b) 1 && $G cat-file -t $b'
t corrupt.adler32-small exit 'git init -q r && cd r && b=$(printf "hello\n" | git hash-object -w --stdin) && flip $(objpath . $b) -1 && $G cat-file -t $b'
t corrupt.adler32-full exit 'git init -q r && cd r && bytes 6 3000 >f && b=$(git hash-object -w f) && flip $(objpath . $b) -1 && $G cat-file -p $b >/dev/null'
t corrupt.adler32-header-ok exact 'git init -q r && cd r && bytes 6 3000 >f && b=$(git hash-object -w f) && flip $(objpath . $b) -1 && $G cat-file -s $b'
# A back-reference that crosses byte 32 makes zigit decode past git's header buffer: an
# error found there (here the adler32 trailer) never reaches git (fuzz_git.py seed 1).
t corrupt.adler32-past-header exact 'git init -q r && cd r && b=$(printf "%040d" 0 | git hash-object -w --stdin) && flip $(objpath . $b) -1 && $G cat-file -t $b && $G cat-file -s $b'
t corrupt.zlib-trailing-tree exit 'history r && cd r && p=$(objpath . $tr1) && chmod u+w $p && printf X >>$p && $G cat-file -p $tr1'
t corrupt.zlib-trailing-commit exit 'history r && cd r && p=$(objpath . $c1) && chmod u+w $p && printf X >>$p && $G cat-file -p $c1'
t corrupt.zlib-trailing-blob known 'git init -q r && cd r && b=$(printf "hello\n" | git hash-object -w --stdin) && p=$(objpath . $b) && chmod u+w $p && printf X >>$p && $G cat-file -p $b' \
	'git streams blobs and never reads past the zlib end; zigit rejects bytes after the stream for every type'
t corrupt.hash-mismatch known "git init -q r && cd r && y=\$(printf y | git hash-object -w --stdin) && mkdir -p .git/objects/c1 && cp .git/objects/\${y:0:2}/\${y:2} .git/objects/c1/${c:2} && \$G cat-file -p $c" \
	'git cat-file does not verify the object name; zigit checks every read'

# ---------------------------------------------------------------- mktree (zigit writes trees, git reads)
t mktree.basic exact 'history r && cd r && git ls-tree $tr1 | $G mktree && git fsck --full --strict'
t mktree.unsorted exact 'history r && cd r && git ls-tree $tr1 | sort -r | $G mktree'
t mktree.tree-vs-file-order exact 'git init -q r && cd r && b=$(printf x | git hash-object -w --stdin) && t=$(printf "" | git mktree) && printf "100644 blob $b\ta.b\n040000 tree $t\ta\n100644 blob $b\ta-\n" | $G mktree && git fsck --full --strict'
t mktree.empty exact 'git init -q r && cd r && printf "" | $G mktree && git cat-file -t 4b825dc642cb6eb9a060e54bf8d69288fbee4904'
t mktree.gitlink exact 'git init -q r && cd r && printf "160000 commit 1111111111111111111111111111111111111111\tsub\n" | $G mktree && git fsck --full --strict'
t mktree.missing-object exit 'git init -q r && cd r && printf "100644 blob 1111111111111111111111111111111111111111\tf\n" | $G mktree'
t mktree.missing-ok exact 'git init -q r && cd r && printf "100644 blob 1111111111111111111111111111111111111111\tf\n" | $G mktree --missing'
t mktree.type-mismatch exit 'history r && cd r && printf "100644 tree $tr1\tf\n" | $G mktree'
t mktree.slash exit 'history r && cd r && printf "100644 blob $b1\ta/b\n" | $G mktree'
t mktree.unicode exact 'history r && cd r && printf "100644 blob $b1\tñandú 🦤\n" | $G mktree && git ls-tree $(printf "100644 blob $b1\tñandú 🦤\n" | git mktree)'
t mktree.sha256 exact 'history r sha256 && cd r && git ls-tree $tr1 | $G mktree && git fsck --full --strict'

# ---------------------------------------------------------------- commit-tree (zigit writes commits, git reads)
t commit.root exact 'history r && cd r && c=$($G commit-tree $tr1 -m root) && echo $c && git cat-file -p $c && git fsck --full --strict'
t commit.parents exact 'history r && cd r && $G commit-tree $tr1 -p $c1 -p $c2 -m merge && git fsck --full --strict'
t commit.paragraphs exact 'history r && cd r && c=$($G commit-tree $tr1 -m one -m "two\nlines" -m three) && git cat-file -p $c'
t commit.stdin-message exact 'history r && cd r && c=$(printf "from stdin\n\nbody" | $G commit-tree $tr1) && git cat-file -p $c | od -c | tail -4'
t commit.file-message exact 'history r && cd r && printf "file msg" >m && c=$($G commit-tree $tr1 -F m) && git cat-file -p $c'
t commit.empty-message exact 'history r && cd r && c=$(printf "" | $G commit-tree $tr1) && git cat-file -p $c'
t commit.abbrev exact 'history r && cd r && $G commit-tree ${tr1:0:8} -p ${c1:0:6} -m abbrev'
t commit.tree-is-commit exact 'history r && cd r && $G commit-tree $c1 -m m'
t commit.parent-is-tag exact 'history r && cd r && $G commit-tree $tr1 -p $tg -m m'
t commit.duplicate-parent exact 'history r && cd r && $G commit-tree $tr1 -p $c1 -p $c1 -m dup'
t commit.ident-crud exact 'history r && cd r && GIT_AUTHOR_NAME=" <Ana;> " GIT_AUTHOR_EMAIL="<ana@x>" $G commit-tree $tr1 -m m'
t commit.at-date exact 'history r && cd r && GIT_AUTHOR_DATE="@1700000000 +0530" $G commit-tree $tr1 -m m'
t commit.parent-not-commit exit 'history r && cd r && $G commit-tree $tr1 -p $b1 -m m'
t commit.ambiguous-parent exit 'git init -q r && cd r && ambigcommit 206 486 && t=$(printf "" | git mktree) && $G commit-tree $t -p ba7a -m m'
t commit.ambiguous-parent-resolved exact 'git init -q r && cd r && ambigcommit 206 486 && t=$(printf "" | git mktree) && $G commit-tree $t -p ba7a9 -m m && $G commit-tree $t -p ba7a8 -m m'
t commit.tree-missing exit 'git init -q r && cd r && $G commit-tree 1111111111111111111111111111111111111111 -m m'
t commit.sha256 exact 'history r sha256 && cd r && c=$($G commit-tree $tr1 -p $c2 -m m) && git cat-file -p $c && git fsck --full --strict'
t commit.chain-then-git-log exact 'history r && cd r && a=$($G commit-tree $tr1 -m a) && b=$($G commit-tree $sub -p $a -m b) && git update-ref refs/heads/master $b && git log --format="%H %T %P %an %s" && git fsck --full --strict'
