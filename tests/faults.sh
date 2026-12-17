#!/usr/bin/env bash
# Fault injection for object writes: every command that writes an object runs under strace
# with one system call made to fail, in a fresh repository.
#
# Properties checked for each (command, fault):
#   - the exit code is the expected one (a failed link falls back to rename, like git);
#   - .git/objects holds only well-named objects: no temporary or half-written file;
#   - on failure the object is absent; on success its name equals git's;
#   - `git fsck --strict` is clean;
#   - running the command again without the fault succeeds with git's object name.
# git itself is not run under faults: it leaves tmp_obj_* behind on ENOSPC (LEDGER.md).
#
# Usage: tests/faults.sh path/to/zigit      (needs strace; exits 0 with a note if missing)
set -u

ZIGIT=$(realpath "$1")
# Optional injector for environments without ptrace. Receives SPEC PROGRAM ARGS...
inject() {
	local spec=$1
	shift
	if [ -n "${ZIGIT_FAULT_INJECTOR:-}" ]; then
		"$ZIGIT_FAULT_INJECTOR" "$spec" "$@"
	else
		strace -f -qq -o /dev/null -e "inject=$spec" "$@"
	fi
}
if [ -z "${ZIGIT_FAULT_INJECTOR:-}" ] && ! command -v strace >/dev/null; then
	echo "faults: strace not found, skipped"
	exit 0
fi
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/zigit-faults.XXXXXX")
trap 'chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT

export LC_ALL=C TZ=UTC HOME=$ROOT/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_CEILING_DIRECTORIES=$ROOT
export GIT_AUTHOR_NAME='A U Thor' GIT_AUTHOR_EMAIL=author@example.com GIT_AUTHOR_DATE='1112911993 -0700'
export GIT_COMMITTER_NAME='C O Mitter' GIT_COMMITTER_EMAIL=committer@example.com GIT_COMMITTER_DATE='1112912053 -0700'
unset GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_INDEX_FILE
mkdir -p "$HOME"

pass=0 fail=0
failed=()

# Fresh repository with the inputs every command needs: a file, a blob and a tree.
setup() {
	git init -q "$1" && cd "$1" || exit 2
	printf 'fault injection\n' > f
	BLOB=$(git hash-object -w --stdin <<<'existing blob')
	printf '100644 blob %s\tb\n' "$BLOB" > tree.in
	TREE=$(git mktree < tree.in)
}

# The command under test, run by $1 (git or zigit, or a strace prefix plus zigit).
run_cmd() {
	local cmd=$1
	shift
	case $cmd in
	hash-object) "$@" hash-object -w f ;;
	mktree) printf '100644 blob %s\tb\n100644 blob %s\tc\n' "$BLOB" "$BLOB" | "$@" mktree ;;
	commit-tree) "$@" commit-tree "$TREE" -m 'fault injection' ;;
	esac
}

# Files under objects/ that are not a well-named loose object.
stray_files() {
	find .git/objects -type f ! -path '.git/objects/info/*' ! -path '.git/objects/pack/*' |
		sed 's|^\.git/objects/||' | grep -Ev '^[0-9a-f]{2}/[0-9a-f]{38}$' || true
}

# 1-based index, among the openat calls of a clean run (in its own repository), of the one
# that opens the temporary file.
tmpfile_openat() {
	local trace=$ROOT/trace-$1
	(setup "$ROOT/probe-$1" && run_cmd "$1" strace -f -qq -o "$trace" -e trace=openat "$ZIGIT" >/dev/null 2>&1)
	sed -n '1,/O_TMPFILE/p' "$trace" | grep -c 'openat('
}

# name | strace -e inject=... (empty: no strace) | expected outcome
FAULTS=(
	"write-enospc|pwritev,pwrite64,write:error=ENOSPC|fail"
	"write-eio|pwritev,pwrite64,write:error=EIO|fail"
	"link-eio|link,linkat:error=EIO|ok"
	"link-exdev|link,linkat:error=EXDEV|ok"
	"link-eperm|link,linkat:error=EPERM|ok"
	"link-and-rename-eio|link,linkat,rename,renameat,renameat2:error=EIO|fail"
	"mkdir-enospc|mkdir,mkdirat:error=ENOSPC|fail"
	"tmpfile-unsupported|TMPFILE:error=EOPNOTSUPP|ok"
	"objects-read-only||fail"
)

for cmd in hash-object mktree commit-tree; do
	[ -n "${ZIGIT_FAULT_INJECTOR:-}" ] || tmpfile_at=$(tmpfile_openat "$cmd")
	setup "$ROOT/ref-$cmd"
	want=$(run_cmd "$cmd" git)
	cd "$ROOT" || exit 2
	for spec in "${FAULTS[@]}"; do
		IFS='|' read -r name inject expect <<<"$spec"
		case_name="$cmd/$name"
		setup "$ROOT/$cmd-$name"
		if [ "$name" = objects-read-only ]; then
			chmod -R a-w .git/objects
			out=$(run_cmd "$cmd" "$ZIGIT" 2>"$ROOT/err")
			rc=$?
			chmod -R u+w .git/objects
		else
			if [[ -z ${ZIGIT_FAULT_INJECTOR:-} && $inject == TMPFILE:* ]]; then
				inject="openat:when=$tmpfile_at:${inject#TMPFILE:}"
			fi
			out=$(run_cmd "$cmd" inject "$inject" "$ZIGIT" 2>"$ROOT/err")
			rc=$?
		fi
		problems=()
		if [ "$expect" = ok ]; then
			[ $rc -eq 0 ] || problems+=("rc=$rc, expected 0")
			[ "$out" = "$want" ] || problems+=("printed '$out', git prints '$want'")
		else
			[ $rc -ne 0 ] || problems+=("rc=0, expected a failure")
			[ ! -e ".git/objects/${want:0:2}/${want:2}" ] || problems+=("object exists after a failure")
		fi
		stray=$(stray_files)
		[ -z "$stray" ] || problems+=("stray files: $(echo $stray)")
		git fsck --strict >/dev/null 2>&1 || problems+=("git fsck --strict fails")
		retry=$(run_cmd "$cmd" "$ZIGIT" 2>&1)
		[ $? -eq 0 ] && [ "$retry" = "$want" ] || problems+=("retry without fault: '$retry'")
		if [ ${#problems[@]} -eq 0 ]; then
			pass=$((pass + 1))
		else
			fail=$((fail + 1))
			failed+=("$case_name")
			echo "FAIL $case_name (rc=$rc): ${problems[*]}"
			sed 's/^/    stderr: /' "$ROOT/err"
		fi
		cd "$ROOT" || exit 2
	done
done

# Config edits must leave the original in place on either write or publish failure.
for fault in write,writev,pwrite64,pwritev:error=ENOSPC rename,renameat,renameat2:error=EIO; do
	setup "$ROOT/config-${fault%%,*}"
	cp .git/config original
	cp original expected
	git config -f expected test.key value
	inject "$fault" "$ZIGIT" config test.key value 2>/dev/null
	if [ $? -eq 4 ] &&
	   test ! -e .git/config.lock && cmp original .git/config &&
	   "$ZIGIT" config test.key value && cmp expected .git/config; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
		failed+=("config/$fault")
	fi
done
# Exercise the index lock without tracing. Force a write failure with a
# file size limit, and a rename failure with a directory as destination.
setup "$ROOT/index-lock"
git add f && cp .git/index original && mkdir target || exit 2
args=(update-index --add --cacheinfo "100644,$BLOB,extra")
(trap '' XFSZ; ulimit -f 0; "$ZIGIT" "${args[@]}") 2>/dev/null
if [ $? -eq 128 ] && cmp original .git/index && [ ! -e .git/index.lock ] &&
	"$ZIGIT" "${args[@]}" && [ "$(git rev-parse :extra)" = "$BLOB" ]; then
	pass=$((pass + 1))
else
	fail=$((fail + 1)); failed+=("index/write")
fi
GIT_INDEX_FILE=target "$ZIGIT" read-tree --empty 2>/dev/null
if [ $? -eq 128 ] && [ -d target ] && [ ! -e target.lock ] && rmdir target &&
	GIT_INDEX_FILE=target "$ZIGIT" read-tree "$TREE" && [ "$(GIT_INDEX_FILE=target git write-tree)" = "$TREE" ]; then
	pass=$((pass + 1))
else
	fail=$((fail + 1)); failed+=("index/rename")
fi

echo "faults: pass=$pass fail=$fail"
[ $fail -eq 0 ] || { printf '  %s\n' "${failed[@]}"; exit 1; }
