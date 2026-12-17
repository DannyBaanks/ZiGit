#!/usr/bin/env bash
# Fault injection for objects, config, the index and refs. The object tests
# run each command in a fresh repository with a simulated syscall failure.
#
# Properties checked for each (command, fault):
#   - the exit code is the expected one (a failed link falls back to rename, like git);
#   - .git/objects holds only well-named objects: no temporary or half-written file;
#   - on failure the object is absent; on success its name equals git's;
#   - `git fsck --strict` is clean;
#   - running the command again without the fault succeeds with git's object name.
# In the object tests git itself is not run under faults: it leaves tmp_obj_* behind on ENOSPC (LEDGER.md).
#
# Usage: tests/faults.sh path/to/zigit (strace) or, on Linux without ptrace,
# ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults
set -u

ZIGIT=$(realpath "$1")
# The F2 injector denies all calls of a given type. When using seccomp,
# use the bundled notification helper for per-occurrence faults in refs.
REF_INJECTOR=$(realpath "$(dirname "$0")/refsfaults_inject.py")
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

# Linked worktree metadata and mv rollback. Deny all writes of one class
# so the probes do not depend on merged trace ordinals.
for tree_op in add remove mv; do
    setup "$ROOT/tree-$tree_op"
    git add f && git commit -qm initial && cp .git/index original || exit 2
    case $tree_op in
        add) args=(worktree add -q linked); fault=rename,renameat,renameat2:error=EIO ;;
        remove) git worktree add -q --orphan linked || exit 2
                args=(worktree remove linked); fault=unlink,unlinkat:error=EIO ;;
        mv) echo existing >dest; args=(mv -f f dest); fault=write,writev,pwrite64,pwritev:error=ENOSPC ;;
    esac
    inject "$fault" "$ZIGIT" "${args[@]}" 2>/dev/null
    if [ $? -ne 0 ] && cmp original .git/index && [ -z "$(find . -name '*.lock')" ] &&
        case $tree_op in
            add) [ ! -e linked ] && [ ! -e .git/worktrees/linked ] && [ ! -e .git/refs/heads/linked ] ;;
            remove) [ -f linked/.git ] && [ -f .git/worktrees/linked/HEAD ] ;;
            mv) [ "$(cat f)" = 'fault injection' ] && [ "$(cat dest)" = existing ] ;;
        esac && "$ZIGIT" "${args[@]}" >/dev/null && git fsck --strict >/dev/null 2>&1; then
        echo "ok     tree/$tree_op"
        ((pass+=1))
    else
        failed+=("tree/$tree_op")
        ((fail+=1))
    fi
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
# A failed blob write must preserve the previous file and index.
for fault in ENOSPC EIO; do
	setup "$ROOT/checkout-$fault"
	git add f && cp .git/index original && echo local >f || exit 2
	inject "write,writev,pwrite64,pwritev:error=$fault" "$ZIGIT" checkout-index -fu f 2>/dev/null
	if [ $? -ne 0 ] && [ "$(cat f)" = local ] && cmp original .git/index &&
	   [ ! -e .git/index.lock ] && [ "$(find . -maxdepth 1 -type f | wc -l)" -eq 3 ] &&
	   "$ZIGIT" checkout-index -fu f && git diff-files --quiet; then
		pass=$((pass + 1))
	else
		fail=$((fail + 1)); failed+=("checkout/$fault")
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

# Refs. Probe both writers on a successful run, then fail exactly one
# occurrence at a time. Git writes the oid and LF separately and appends
# directly to logs. ZiGit copies an existing log and stages the new line.
# Match the operations by destination, not by a shared syscall number.
ref_calls=write,writev,pwrite64,pwritev,rename,renameat,renameat2
export REF_TRACE=$ROOT/refs.trace
trace_ref() {
	local spec=$1
	shift
	: >"$REF_TRACE"
	if [[ -n ${ZIGIT_FAULT_INJECTOR:-} ]]; then
		"$REF_INJECTOR" "$spec" "$@"
	elif [[ $spec == *:when=0 ]]; then
		strace -f -qq -o "$REF_TRACE" -e "trace=$ref_calls" "$@"
	else
		strace -f -qq -o "$REF_TRACE" -e "trace=$ref_calls" -e "inject=$spec" "$@"
	fi
}

# A path missing from one snapshot may be created/deleted. A path in
# both snapshots must survive, with one entire version of its contents.
check_refs() {
	local path
	while read -r path; do
		if [[ -d $path && ! -L $path && $path != *.lock ]]; then
			[[ -d $before/$path ]] && continue
			[[ -d $after/$path && -n $(find "$path" -type f -print -quit) ]] && continue
		elif [[ -f $path && ! -L $path && $path != *.lock ]]; then
			cmp -s "$path" "$before/$path" || cmp -s "$path" "$after/$path" || problems+=("unexpected bytes: $path")
			continue
		fi
		problems+=("stray path: $path")
	done < <(find .git)
	while read -r path; do
		[[ ! -f $after/$path || -f $path ]] || problems+=("lost $path")
	done < <(cd "$before" && find .git -type f)
}

ref_faults() {
	local impl=$1 exe=$2 probe=$base/$1-probe
	shift 2
	local -a writes=("$@") calls errors
	local -A seen=()
	local call op fault key rc dir spec case_name i=0 j=0
	cp -a "$before" "$probe" && cd "$probe" || exit 2
	trace_ref "$ref_calls:when=0" "$exe" "${args[@]}" <"$base/input" || exit 2
	mapfile -t calls < <(sed -nE 's/^ *([0-9]+ +)?([a-z0-9]+) *\(.*/\2/p' "$REF_TRACE")
	if [[ $impl == zigit ]]; then
		diff -r "$after/.git" .git || exit 2
	fi
	for call in "${calls[@]}"; do
		seen[$call]=$(( ${seen[$call]:-0} + 1 ))
		if [[ $call == rename* ]]; then
			op=publish
			((j+=1))
			errors=(EIO)
		else
			op=${writes[i]:?unexpected write in $impl}
			((i+=1))
			errors=(ENOSPC EIO)
		fi
		for fault in "${errors[@]}"; do
			spec="$call:when=${seen[$call]}:error=$fault"
			case_name="refs/$scenario/$spec"
			key=$op-$fault
			dir=$base/$impl-$spec
			cp -a "$before" "$dir" && cd "$dir" || exit 2
			trace_ref "$spec" "$exe" "${args[@]}" <"$base/input" 2>err
			rc=$?
			if [[ $(grep -c '(INJECTED)' "$REF_TRACE") != 1 ]]; then
				echo "expected one injection for $impl/$case_name" >&2
				exit 2
			fi
			if [[ $impl == git ]]; then
				# symbolic-ref reports log errors but still sets HEAD.
				if [[ $scenario == symbolic && $op == log ]]; then
					[[ $rc == 0 && -s err ]] || exit 2
					sym_result[$fault]=$dir
				else
					[[ $rc == 1 || $rc == 128 || ( $scenario == replace && $rc == 255 ) ]] || exit 2
				fi
				[[ ${oracle[$key]:-$rc} == "$rc" ]] || exit 2
				oracle[$key]=$rc
				((git_injections+=1))
				continue
			fi
			problems=()
			[[ $rc == "${oracle[$key]}" ]] || problems+=("rc=$rc, git=${oracle[$key]}")
			check_refs
			if [[ ${oracle[$key]} == 0 ]]; then
				[[ -s err ]] && diff -qr "${sym_result[$fault]}/.git" .git || problems+=("ignored log failure differs")
			fi
			# Retry from exactly the same post-fault state with each binary.
			mkdir retry && cp -a .git retry/ || exit 2
			(cd retry && git "${args[@]}" <"$base/input") >want || problems+=("git retry failed")
			"$ZIGIT" "${args[@]}" <"$base/input" >out && cmp -s want out &&
				diff -qr retry/.git .git || problems+=("retry differs from git")
			if [[ ${oracle[$key]} != 0 ]]; then
				diff -qr "$after/.git" .git || problems+=("retry differs from clean git")
			fi
			if (( ${#problems[@]} )); then
				echo "FAIL $case_name: ${problems[*]}"
				sed 's/^/    stderr: /' err
				failed+=("$case_name")
				((fail+=1))
			else
				((pass+=1))
			fi
		done
	done
	if (( i != ${#writes[@]} || j == 0 )); then
		echo "incomplete trace: $impl/$scenario ($i writes, $j renames)" >&2
		exit 2
	fi
}

declare -A oracle sym_result
refs_start=$((pass + fail))
git_injections=0
for scenario in replace loose existing missing-log new packed packed-branch packed-head symbolic batch head branch; do
	base=$ROOT/refs-$scenario
	before=$base/before
	after=$base/git-probe
	oracle=()
	setup "$before"
	first=$(git commit-tree "$TREE" -m first) &&
	second=$(git commit-tree "$TREE" -p "$first" -m second) &&
	git symbolic-ref HEAD refs/heads/main &&
	git update-ref HEAD "$first" &&
	git update-ref refs/heads/side "$second" || exit 2
	: >"$base/input"
	git_writes=(ref ref)
	zig_writes=(ref)
	case $scenario in
	replace)
		args=(replace "$first" "$second") ;;
	loose)
		args=(update-ref refs/tags/no-log "$second")
		git update-ref refs/tags/no-log "$first" || exit 2 ;;
	existing)
		args=(update-ref -m move refs/heads/side "$first")
		git_writes+=(log)
		zig_writes+=(log log) ;;
	missing-log|new)
		if [[ $scenario == new ]]; then
			args=(update-ref refs/heads/nested/new "$second")
		else
			git -c core.logAllRefUpdates=false update-ref refs/heads/unlogged "$first" || exit 2
			args=(update-ref refs/heads/unlogged "$second")
		fi
		git_writes+=(log)
		zig_writes+=(log) ;;
	packed|packed-branch|packed-head)
		git tag -a -m peeled example "$first" &&
		git update-ref refs/heads/archive/drop "$first" &&
		git pack-refs --all || exit 2
		git_writes=(packed)
		zig_writes=(packed)
		case $scenario in
		packed) args=(update-ref -d refs/tags/example) ;;
		packed-branch) args=(update-ref -d refs/heads/archive/drop) ;;
		packed-head)
			args=(update-ref -d HEAD)
			git_writes+=(headlog)
			zig_writes=(headlog headlog packed) ;;
		esac ;;
	symbolic)
		args=(symbolic-ref -m switch HEAD refs/heads/side)
		git_writes=(log ref)
		zig_writes=(ref log log) ;;
	batch)
		printf 'update refs/heads/side %s\ncreate refs/heads/nested/new %s\n' "$first" "$second" >"$base/input"
		args=(update-ref -m batch --stdin)
		git_writes=(ref ref new new log newlog)
		zig_writes=(ref log log new newlog) ;;
	head|branch)
		name=HEAD
		[[ $scenario == branch ]] && name=refs/heads/main
		args=(update-ref -m advance "$name" "$second")
		if [[ $scenario == head ]]; then
			git_writes+=(headlog log)
		else
			git_writes+=(log headlog)
		fi
		zig_writes+=(log log headlog headlog) ;;
	esac
	ref_faults git "$(command -v git)" "${git_writes[@]}"
	ref_faults zigit "$ZIGIT" "${zig_writes[@]}"
done

echo "refs: $((pass + fail - refs_start)) ZiGit injections, $git_injections Git injections"
# Probe the actual syscalls used for the pack, reverse index and index.
# Ignore the final hash printed to stdout after publication.
setup "$ROOT/pack-source"
echo "$BLOB" | git pack-objects --stdout >"$ROOT/input.pack" || exit 2
echo "$BLOB" >"$ROOT/pack.ids"
git update-ref HEAD "$(git commit-tree "$TREE" -m bundle)" &&
git bundle create "$ROOT/input.bundle" HEAD || exit 2
printf 'blob\nmark :1\ndata 4\npack\ndone\n' >"$ROOT/input.fast"
for pack_op in index-pack pack-objects unbundle fast-import; do
if [[ $pack_op == index-pack ]]; then
    pack_args=(index-pack --stdin)
    pack_input=$ROOT/input.pack
elif [[ $pack_op == fast-import ]]; then
    pack_args=(fast-import --quiet)
    pack_input=$ROOT/input.fast
elif [[ $pack_op == unbundle ]]; then
    pack_args=(bundle unbundle -)
    pack_input=$ROOT/input.bundle
else
    pack_args=(pack-objects .git/objects/pack/pack)
    pack_input=$ROOT/pack.ids
fi
setup "$ROOT/$pack_op-probe"
trace_ref "$ref_calls:when=0" "$ZIGIT" "${pack_args[@]}" <"$pack_input" >/dev/null || exit 2
git verify-pack .git/objects/pack/*.idx || exit 2
mapfile -t pack_calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
declare -A pack_seen=()
published=0
for entry in "${pack_calls[@]}"; do
	call=${entry#*:}
	pack_seen[$entry]=$(( ${pack_seen[$entry]:-0} + 1 ))
	errors=(ENOSPC EIO)
	if [[ $call == rename* ]]; then
		errors=(EIO)
		((published+=1))
	fi
	for fault in "${errors[@]}"; do
		spec="$call:when=${pack_seen[$entry]}:error=$fault"
		setup "$ROOT/$pack_op-$spec"
		trace_ref "$spec" "$ZIGIT" "${pack_args[@]}" <"$pack_input" >out 2>err
		rc=$?
		if [[ $rc == 128 && ! -s out && -z $(find .git -name "tmp_pack_*") && -z $(find .git/objects/pack -type f) ]] &&
		   grep -q '(INJECTED)' "$REF_TRACE" &&
		   "$ZIGIT" "${pack_args[@]}" <"$pack_input" >/dev/null &&
		   git verify-pack .git/objects/pack/*.idx; then
			echo "ok     $pack_op/$spec"
			((pass+=1))
		else
			echo "FAIL   $pack_op/$spec"
			failed+=("$pack_op/$spec")
			((fail+=1))
		fi
	done
	if [[ $published == 3 ]]; then break; fi
done
[[ $published == 3 ]] || exit 2
done
# Both endpoints inherit the injector. Probe the pack writes and ref
# renames independently of the number of packets written to the pipes.
transport_fixture() {
    git init -qb main --bare "$1" || exit 2
    if [[ $operation == fetch ]]; then
        cd "$1" || exit 2
        args=(fetch -q "$ROOT/transport-src" '+refs/heads/*:refs/remotes/origin/*')
        printf 'previous\n' >FETCH_HEAD
    else
        cd "$ROOT/transport-src" || exit 2
        args=("$operation" -q --atomic "$1" main topic)
    fi
}
git init -qb main "$ROOT/transport-src" &&
git -C "$ROOT/transport-src" commit -qm start --allow-empty &&
git -C "$ROOT/transport-src" branch topic || exit 2
for operation in fetch push send-pack; do
    transport_fixture "$ROOT/$operation-probe"
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" || exit 2
    # strace numbers when= per tracee, and client and server both write
    # here, so count per pid when the trace has one.
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A seen_transport=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        seen_transport[$entry]=$(( ${seen_transport[$entry]:-0} + 1 ))
        case "$call" in
            pwrite*) errors=(ENOSPC EIO) ;;
            rename*) ((published+=1)); errors=(EIO) ;;
            write*) [[ $published == 3 ]] || continue; errors=(ENOSPC EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${seen_transport[$entry]}:error=$fault"
            target="$ROOT/$operation-$spec"
            transport_fixture "$target"
            if ! trace_ref "$spec" "$ZIGIT" "${args[@]}" >out 2>err &&
               grep -q '(INJECTED)' "$REF_TRACE" &&
               [[ -z $(find "$target" -name '*.lock' -o -type f \( -path '*/objects/*' -o -path '*/refs/*' -o -path '*/logs/*' \)) ]] &&
               [[ $operation != fetch || $(cat "$target/FETCH_HEAD") == previous ]] &&
               "$ZIGIT" "${args[@]}" &&
               [[ $(git -C "$target" show-ref | wc -l) == 2 ]] &&
               git -C "$target" fsck --strict >out 2>err; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec"
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
    [[ $published -ge 5 ]] || exit 2
done

# Probe the actual publication order. Check every write and rename up to
# the final reporting write, including index publication after worktree files.
for operation in merge cherry-pick; do
    fixture=$ROOT/f5-$operation
    git init -q -b main "$fixture" && cd "$fixture" || exit 2
    echo old >f && git add f && git commit -qm base &&
    git checkout -qb side && echo new >f && echo added >g &&
    git add f g && git commit -qm change && git checkout -q main &&
    echo ours >h && git add h && git commit -qm ours || exit 2
    if [[ $operation == merge ]]; then
        args=(merge -m joined side)
    else
        args=(cherry-pick -x side)
    fi
    cp -a "$fixture" "$fixture-probe" && cd "$fixture-probe" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" >/dev/null || exit 2
    mapfile -t calls < <(sed -nE 's/^ *([0-9]+ +)?([a-z0-9]+) *\(.*/\2/p' "$REF_TRACE")
    [[ ${calls[-1]} == write* && ${calls[-2]} == rename* ]] || exit 2
    unset seen
    declare -A seen=()
    for call in "${calls[@]:0:${#calls[@]}-1}"; do
        seen[$call]=$(( ${seen[$call]:-0} + 1 ))
        errors=(ENOSPC EIO)
        if [[ $call == rename* ]]; then errors=(EIO); fi
        for fault in "${errors[@]}"; do
            spec="$call:when=${seen[$call]}:error=$fault"
            cp -a "$fixture" "$fixture-$spec" && cd "$fixture-$spec" || exit 2
            trace_ref "$spec" "$ZIGIT" "${args[@]}" >"$ROOT/out" 2>"$ROOT/err"
            rc=$?
            # Loose object publication retries once via rename. A recovered
            # write must yield exactly the clean probe, including reflogs.
            if grep -q '(INJECTED)' "$REF_TRACE" && {
                   if [[ $rc == 128 ]]; then
                       diff -r --exclude=objects "$fixture" . >"$ROOT/delta" &&
                       "$ZIGIT" "${args[@]}" >/dev/null
                   else
                       [[ $rc == 0 && $call == pwrite* ]]
                   fi
               } &&
               diff -r --exclude=index "$fixture-probe" . >"$ROOT/delta" &&
               diff <(git -C "$fixture-probe" ls-files -s) <(git ls-files -s) &&
               git fsck --strict >/dev/null 2>&1 &&
               [[ $(cat f) == new && $(cat g) == added && -z $(git status --porcelain) ]]; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec rc=$rc"
                head "$ROOT/err" "$ROOT/delta" 2>/dev/null
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
done

# F9. A failed rename may leave a completed pack, but all IDs from
# before maintenance must still be readable, including staged-only data.
for operation in repack gc midx-write maintenance-refs maintenance-loose; do
    fixture="$ROOT/maint-$operation"
    git init -qb main "$fixture" && cd "$fixture" &&
    echo base >file && git add file && git commit -qm base &&
    git repack -ad && echo second >file && git commit -qam second &&
    echo staged >file && git add file &&
    git cat-file --batch-all-objects --batch-check | sort >"$ROOT/maint-ids" || exit 2
    args=(repack -adn)
    [[ $operation == gc ]] && args=(gc --quiet)
    [[ $operation == midx-write ]] && args=(multi-pack-index write)
    [[ $operation == maintenance-refs ]] && args=(maintenance run --task=pack-refs)
    [[ $operation == maintenance-loose ]] && args=(maintenance run --task=loose-objects)
    cp -a "$fixture" "$fixture-probe" && cd "$fixture-probe" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A maint_seen=()
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        maint_seen[$entry]=$(( ${maint_seen[$entry]:-0} + 1 ))
        case "$call" in
            *write*) errors=(ENOSPC EIO) ;;
            rename*) errors=(EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${maint_seen[$entry]}:error=$fault"
            target="$fixture-$entry-$spec"
            cp -a "$fixture" "$target" && cd "$target" || exit 2
            if ! trace_ref "$spec" "$ZIGIT" "${args[@]}" >out 2>err &&
               grep -q '(INJECTED)' "$REF_TRACE" &&
               [[ -z $(find .git \( -name '*.lock' -o -name 'tmp_*' \)) ]] &&
               git fsck --strict >/dev/null 2>&1 &&
               diff "$ROOT/maint-ids" <(git cat-file --batch-all-objects --batch-check | sort) &&
               "$ZIGIT" "${args[@]}" && git fsck --strict >/dev/null 2>&1; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec"
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
done
# F11. Prewrite the blobs to isolate worktree, index and state writes.
# The first am batch creates the numbered message and progress files.
for operation in apply-index am-state; do
    fixture="$ROOT/patch-$operation"
    git init -qb main "$fixture" && cd "$fixture" &&
    echo old >f && echo old >g && git add f g && git commit -qm base &&
    echo changed >f && echo next >g && git diff >p &&
    git hash-object -w f g >/dev/null || exit 2
    if [[ $operation == apply-index ]]; then
        git restore f g || exit 2
        args=(apply --index p)
    else
        git commit -qam changed && git format-patch --stdout -1 >mail &&
        git reset -q --hard HEAD^ || exit 2
        args=(am -q mail)
    fi
    cp -a "$fixture" "$fixture-probe" && cd "$fixture-probe" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A patch_seen=()
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        patch_seen[$entry]=$(( ${patch_seen[$entry]:-0} + 1 ))
        # Sample both the first and a later state file while publishing
        # the initial mailbox. Later batches can validly leave a resumable am.
        if [[ $operation == am-state && ${patch_seen[$entry]} != 1 && ${patch_seen[$entry]} != 4 ]]; then
            continue
        fi
        case "$call" in
            *write*) errors=(ENOSPC EIO) ;;
            rename*) errors=(EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${patch_seen[$entry]}:error=$fault"
            target="$fixture-$entry-$spec"
            cp -a "$fixture" "$target" && cd "$target" || exit 2
            if ! trace_ref "$spec" "$ZIGIT" "${args[@]}" >"$ROOT/out" 2>"$ROOT/err" &&
               grep -q '(INJECTED)' "$REF_TRACE" &&
               diff -r "$fixture" . >"$ROOT/delta" &&
               "$ZIGIT" "${args[@]}" &&
               git apply -R --index --check p &&
               [[ ! -e .git/rebase-apply ]] &&
               diff <(git -C "$fixture-probe" rev-parse HEAD) <(git rev-parse HEAD) &&
               git diff --exit-code && git fsck --strict >/dev/null 2>&1; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec"
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
done
# F11. Probe each staged write and publication before the stdout flush.
# Complete unreachable note objects may survive an aborted publication.
for operation in bisect notes; do
    fixture="$ROOT/hist2-$operation"
    git init -qb main "$fixture" && cd "$fixture" &&
    git commit -qm one --allow-empty && git commit -qm two --allow-empty &&
    git commit -qm three --allow-empty || exit 2
    args=(bisect start --no-checkout HEAD HEAD~2)
    if [[ $operation == notes ]]; then
        git notes add -m first || exit 2
        args=(notes append -m second)
    fi
    hist2_snapshot() {
        find .git -type f ! -path '.git/objects/*' -print0 | sort -z | xargs -0 sha256sum
    }
    hist2_snapshot >"$ROOT/hist2-before"
    cp -a "$fixture" "$fixture-probe" && cd "$fixture-probe" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" >out || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    hist2_snapshot >"$ROOT/hist2-after"
    declare -A hist2_seen=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        hist2_seen[$entry]=$(( ${hist2_seen[$entry]:-0} + 1 ))
        case "$call" in
            *write*) ((published == 0)) || continue; errors=(ENOSPC EIO) ;;
            rename*) published=1; errors=(EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${hist2_seen[$entry]}:error=$fault"
            target="$fixture-$entry-$spec"
            cp -a "$fixture" "$target" && cd "$target" || exit 2
            # A single object write error can recover via Repo.writeWithHeader's
            # second (rename) attempt. Require the exact successful state then.
            recovered=0
            trace_ref "$spec" "$ZIGIT" "${args[@]}" >out 2>err && recovered=1
            if [[ $recovered == 0 ]] &&
               diff "$ROOT/hist2-before" <(hist2_snapshot) &&
               git fsck --strict >/dev/null 2>&1; then
                "$ZIGIT" "${args[@]}" >out || exit 2
            elif [[ $operation != notes || $call != pwrite* || $recovered != 1 ]]; then
                echo "FAIL   $operation/$spec (rollback)"
                failed+=("$operation/$spec")
                ((fail+=1))
                continue
            fi
            if
               grep -q '(INJECTED)' "$REF_TRACE" &&
               [[ -z $(stray_files) ]] &&
               diff "$ROOT/hist2-after" <(hist2_snapshot) &&
               git fsck --strict >/dev/null 2>&1; then
                echo "ok     $operation/$spec"
                ((pass+=1))
            else
                echo "FAIL   $operation/$spec"
                failed+=("$operation/$spec")
                ((fail+=1))
            fi
        done
    done
    ((published)) || exit 2
done
# Rerere publishes an image and MERGE_RR together. Exercise both writes
# and both renames, including rollback after the image is already visible.
rr_fixture=$ROOT/rr-fixture
git init -q "$rr_fixture" && cd "$rr_fixture" || exit 2
echo root >f && git add f && git commit -qm root &&
git checkout -qb side && echo side >f && git commit -qam side &&
git checkout -q - && echo ours >f && git commit -qam ours || exit 2
git -c rerere.enabled=false merge side >/dev/null 2>&1
[[ $? == 1 ]] && mkdir .git/rr-cache || exit 2
for image in preimage postimage; do
    if [[ $image == postimage ]]; then
        cd "$rr_fixture" && git rerere 2>/dev/null && echo fixed >f || exit 2
    fi
    probe=$ROOT/rr-$image
    cp -a "$rr_fixture" "$probe" && cd "$probe" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" rerere 2>"$ROOT/err" || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A rr_seen=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        rr_seen[$entry]=$(( ${rr_seen[$entry]:-0} + 1 ))
        case "$call" in
            rename*) ((published+=1)); errors=(EIO) ;;
            *write*) [[ $published == 0 ]] || continue; errors=(ENOSPC EIO) ;;
            *) continue ;;
        esac
        for fault in "${errors[@]}"; do
            spec="$call:when=${rr_seen[$entry]}:error=$fault"
            cp -a "$rr_fixture" "$probe-$spec" && cd "$probe-$spec" || exit 2
            trace_ref "$spec" "$ZIGIT" rerere 2>"$ROOT/err"
            rc=$?
            if [[ $rc == 128 ]] && grep -q '(INJECTED)' "$REF_TRACE" &&
               diff -r "$rr_fixture" . >"$ROOT/delta" &&
               "$ZIGIT" rerere 2>"$ROOT/err" && diff -r "$probe" . >"$ROOT/delta"; then
                echo "ok     rerere/$image/$spec"
                ((pass+=1))
            else
                echo "FAIL   rerere/$image/$spec"
                failed+=("rerere/$image/$spec")
                ((fail+=1))
            fi
        done
        [[ $published == 2 ]] && break
    done
    [[ $published == 2 ]] || exit 2
done
source "$(dirname "$REF_INJECTOR")/net_faults.sh"
# Embedded repositories isolate the metadata writes from transport. Pre-store
# the immutable blob to focus add on its index, config and .gitmodules locks.
sub_fixture() {
    git init -qb main "$1" && cd "$1" &&
    git init -qb main child && git -C child commit --allow-empty -qm first || exit 2
    if [[ $operation == add ]]; then
        printf '[submodule "child"]\n\tpath = child\n\turl = ./child\n' | git hash-object -w --stdin >/dev/null || exit 2
        args=(submodule add -q ./child)
    else
        git submodule add -q ./child >/dev/null || exit 2
        args=(submodule absorbgitdirs)
    fi
    cp child/.git/config child-original && cp .git/config original || exit 2
}
for operation in add absorbgitdirs; do
    sub_fixture "$ROOT/sub-$operation"
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" 2>err || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A seen_sub=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        seen_sub[$entry]=$(( ${seen_sub[$entry]:-0} + 1 ))
        case $call in
            rename*) ((published+=1)); fault=EIO ;;
            *write*) ((published==0)) || continue; fault=ENOSPC ;;
            *) continue ;;
        esac
        spec="$call:when=${seen_sub[$entry]}:error=$fault"
        sub_fixture "$ROOT/sub-$operation-$spec"
        if ! trace_ref "$spec" "$ZIGIT" "${args[@]}" 2>err &&
           grep -q '(INJECTED)' "$REF_TRACE" && test -d child/.git &&
           cmp original .git/config && cmp child-original child/.git/config &&
           [[ ! -e .git/modules/child && -z $(find . -name '*.lock') ]] &&
           [[ $operation != add || ( ! -e .git/index && ! -e .gitmodules ) ]] &&
           "$ZIGIT" "${args[@]}" 2>err &&
           git -C child fsck --strict >out 2>err &&
           [[ $(git rev-parse :child) == "$(git -C child rev-parse HEAD)" ]]; then
            echo "ok     sub-$operation/$spec"
            ((pass+=1))
        else
            echo "FAIL   sub-$operation/$spec"
            failed+=("sub-$operation/$spec")
            ((fail+=1))
        fi
    done
    ((published>=3)) || exit 2
done
# Use a deterministic signer so every failing write has a repeatable object id.
# The child checks both of its writes. Count each syscall separately per pid.
base=$ROOT/sign-base
git init -qb main "$base" && cd "$base" &&
echo base >f && git add f && git commit -qm base &&
git config gpg.program "$ROOT/sign-program" || exit 2
cat >"$ROOT/sign-program" <<'SIGN'
#!/bin/sh
set -e
echo '[GNUPG:] SIG_CREATED D 1 8 00 1 1234' >&2
printf '%s\n' '-----BEGIN PGP SIGNATURE-----' '' 'AAAA' '-----END PGP SIGNATURE-----'
SIGN
chmod +x "$ROOT/sign-program"
for op in commit tag; do
    if [[ $op == commit ]]; then
        args=(commit -q --allow-empty -S -m signed)
    else
        args=(tag -s -m signed signed)
    fi
    cp -a "$base" "$ROOT/sign-probe-$op" && cd "$ROOT/sign-probe-$op" || exit 2
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A sign_seen=()
    n=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        sign_seen[$entry]=$(( ${sign_seen[$entry]:-0} + 1 ))
        spec="$call:when=${sign_seen[$entry]}:error=EIO"
        ((n+=1))
        dir="$ROOT/sign-$op-$n"
        cp -a "$base" "$dir" && cd "$dir" || exit 2
        trace_ref "$spec" "$ZIGIT" "${args[@]}" >out 2>err
        rc=$?
        # Repo.writeWithHeader retries an anonymous object write with a
        # named atomic file. A successful retry must publish exactly the probe.
        expected=$base
        if [[ $rc == 0 && $call == pwrite* ]]; then expected=$ROOT/sign-probe-$op; fi
        if grep -q '(INJECTED)' "$REF_TRACE" &&
           git show-ref >refs && git -C "$expected" show-ref | cmp refs - &&
           [[ -z $(find .git -name '*.lock' -o -name 'tmp*') ]] &&
           git fsck --strict >out 2>err &&
           { [[ $rc == 0 ]] || "$ZIGIT" "${args[@]}"; } &&
           git show-ref >refs && git -C "$ROOT/sign-probe-$op" show-ref | cmp refs -; then
            echo "ok     sign-$op/$spec"
            ((pass+=1))
        else
            echo "FAIL   sign-$op/$spec"
            failed+=("sign-$op/$spec")
            ((fail+=1))
        fi
    done
    ((n>=2)) || exit 2
done
for hook in pre-commit prepare-commit-msg commit-msg; do
    dir="$ROOT/sign-$hook"
    cp -a "$base" "$dir" && cd "$dir" &&
    printf '#!/bin/sh\nexit 1\n' >".git/hooks/$hook" &&
    chmod +x ".git/hooks/$hook" && echo change >f || exit 2
    if ! "$ZIGIT" commit -qam rejected && cmp .git/index "$base/.git/index" &&
       git show-ref >refs && git -C "$base" show-ref | cmp refs - &&
       [[ -z $(find .git -name '*.lock') ]]; then
        echo "ok     sign-$hook"
        ((pass+=1))
    else
        echo "FAIL   sign-$hook"
        failed+=("sign-$hook")
        ((fail+=1))
    fi
done
# F13 tools. A bare rewrite keeps the trace to the publishing process.
# Each failure must leave every branch, backup and log at its original value.
tools_fixture() {
    git init -qb main "$1" && cd "$1" || exit 2
    echo before >f && git add f && git commit -qm base || exit 2
    if [[ $operation == filter ]]; then
        git commit --allow-empty -qm empty && git branch side && git config core.bare true && cd .git || exit 2
        args=(filter-branch --prune-empty -- --branches)
    else
        mkdir patches && echo change.patch >patches/series
        { echo "From: Example <a@example.com>"; echo "Date: Sun, 10 Apr 2005 12:00:00 +0200"; echo; echo after >f; git diff; } >patches/change.patch
        git restore f || exit 2
        args=(quiltimport)
    fi
    git show-ref >before-refs && git reflog >before-log || exit 2
    if [[ $operation == quilt ]]; then cp .git/index before-index || exit 2; fi
}
tools_consistent() {
    [[ -z $(find . -name '*.lock' -o -name '*.lock.orig' -o -name .git-rewrite) ]] &&
    git show-ref | cmp - before-refs && git reflog | cmp - before-log &&
    { [[ $operation == filter ]] || { cmp .git/index before-index && [[ $(cat f) == before ]]; }; }
}
export FILTER_BRANCH_SQUELCH_WARNING=1
for operation in filter quilt; do
    tools_fixture "$ROOT/tools-$operation"
    trace_ref "$ref_calls:when=0" "$ZIGIT" "${args[@]}" >out 2>err || exit 2
    mapfile -t calls < <(sed -nE 's/^ *(([0-9]+) +)?([a-z0-9]+) *\(.*/\2:\3/p' "$REF_TRACE")
    declare -A tools_seen=()
    published=0
    for entry in "${calls[@]}"; do
        call=${entry#*:}
        tools_seen[$entry]=$(( ${tools_seen[$entry]:-0} + 1 ))
        case $call in
            rename*) ((published+=1)); fault=EIO ;;
            write|writev) ((published==0)) || continue; fault=ENOSPC ;;
            *) continue ;;
        esac
        spec="$call:when=${tools_seen[$entry]}:error=$fault"
        tools_fixture "$ROOT/tools-$operation-${spec//:/-}"
        if ! trace_ref "$spec" "$ZIGIT" "${args[@]}" >out 2>err &&
           grep -q '(INJECTED)' "$REF_TRACE" && tools_consistent &&
           "$ZIGIT" "${args[@]}" >out 2>err && git fsck --strict >out 2>err &&
           { if [[ $operation == filter ]]; then
                 test "$(git rev-parse main)" = "$(git rev-parse side)" &&
                 test "$(git rev-parse refs/original/refs/heads/main)" = "$(awk 'NR==1 {print $1}' before-refs)" &&
                 test "$(git log -1 --format=%s)" = base
             else test "$(cat f)" = after && git diff --exit-code HEAD; fi; }; then
            echo "ok     tools-$operation/$spec"
            ((pass+=1))
        else
            echo "FAIL   tools-$operation/$spec"
            failed+=("tools-$operation/$spec")
            ((fail+=1))
        fi
    done
    ((published>=3)) || exit 2
done
echo "faults: pass=$pass fail=$fail"
[ $fail -eq 0 ] || { printf '  %s\n' "${failed[@]}"; exit 1; }
