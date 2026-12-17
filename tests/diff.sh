#!/usr/bin/env bash
# Differential suite: every case runs twice in fresh sandboxes, once with $G=git
# and once with $G=zigit, and must produce the same stdout, exit code, .git state
# and (in "exact" mode) stderr. "known" cases are documented divergences.
# Usage: tests/diff.sh path/to/zigit [case-filter-regex]
set -u

ZIGIT=$(realpath "$1")
FILTER=${2:-.}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/zigit-diff.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT

export LC_ALL=C TZ=UTC HOME=$ROOT/home GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$ROOT/gitconfig
export GIT_CEILING_DIRECTORIES=$ROOT
export GIT_AUTHOR_NAME='A U Thor' GIT_AUTHOR_EMAIL=author@example.com GIT_AUTHOR_DATE='1112911993 -0700'
export GIT_COMMITTER_NAME='C O Mitter' GIT_COMMITTER_EMAIL=committer@example.com GIT_COMMITTER_DATE='1112912053 -0700'
unset GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_INDEX_FILE
mkdir -p "$HOME" "$ROOT/bin"
ln -s "$ZIGIT" "$ROOT/bin/zigit"
export PATH="$ROOT/bin:$PATH"
printf '[init]\n\tdefaultBranch = master\n' > "$GIT_CONFIG_GLOBAL"

pass=0 fail=0 known=0
failed_names=()

# Every file of every git dir in the sandbox (minus templates git copies and zigit does not),
# plus the content of HEAD and config files.
snapshot() {
	(cd "$1" && find . -type f ! -path '*/hooks/*' ! -path '*/info/exclude' ! -name description \
		\( -path '*.git/*' -o -path './HEAD' -o -path './config' -o -path './objects/*' -o -path './refs/*' \) | LC_ALL=C sort |
		while read -r f; do
			echo "$f"
			case "$f" in */HEAD | */config) sed 's/^/    /' "$f" ;; esac
		done)
}

run_impl() {
	local dir=$1 impl=$2 script=$3
	mkdir -p "$dir"
	if [ "$impl" = git ]; then G=git; else G=zigit; fi
	(cd "$dir" && G=$G && eval "$script") >"$dir.out" 2>"$dir.err"
	echo $? >"$dir.code"
	sed -i "s#$dir#<DIR>#g" "$dir.out" "$dir.err"
	snapshot "$dir" >"$dir.state"
}

# t NAME MODE SCRIPT [REASON]   MODE: exact | exit | known
t() {
	local name=$1 mode=$2 script=$3 reason=${4:-}
	[[ $name =~ $FILTER ]] || return 0
	local base=$ROOT/cases/$name
	run_impl "$base/git" git "$script"
	run_impl "$base/zigit" zigit "$script"
	local g=$base/git z=$base/zigit report=""
	cmp -s "$g.out" "$z.out" || report+="stdout differs:\n$(diff "$g.out" "$z.out" | head -20)\n"
	cmp -s "$g.code" "$z.code" || report+="exit code: git=$(cat "$g.code") zigit=$(cat "$z.code")\n"
	cmp -s "$g.state" "$z.state" || report+="state differs:\n$(diff "$g.state" "$z.state" | head -20)\n"
	if [ "$mode" = exact ]; then
		cmp -s "$g.err" "$z.err" || report+="stderr differs:\n$(diff "$g.err" "$z.err" | head -20)\n"
	else
		[ -s "$g.err" ] && [ ! -s "$z.err" ] && report+="git wrote to stderr, zigit did not\n"
	fi
	if [ "$mode" = known ]; then
		if [ -n "$report" ]; then
			known=$((known + 1))
			printf 'KNOWN  %s  (%s)\n' "$name" "$reason"
		else
			fail=$((fail + 1)); failed_names+=("$name")
			printf 'FAIL   %s  (marked as known divergence but now matches git: update the case)\n' "$name"
		fi
	elif [ -z "$report" ]; then
		pass=$((pass + 1))
		printf 'ok     %s\n' "$name"
	else
		fail=$((fail + 1)); failed_names+=("$name")
		printf 'FAIL   %s\n' "$name"
		printf '%b' "$report" | sed 's/^/         /'
		printf '         stderr git:   %s\n' "$(head -c 300 "$g.err" | tr '\n' '|')"
		printf '         stderr zigit: %s\n' "$(head -c 300 "$z.err" | tr '\n' '|')"
	fi
}

source "$HERE/cases.sh"
# One file per area from F2 on (cases.d/refs.sh, ...), so parallel work never edits the same file.
for f in "$HERE"/cases.d/*.sh; do
	[ -e "$f" ] && source "$f"
done

echo
echo "git: $(git --version)  zigit: $("$ZIGIT" --version)"
echo "pass=$pass fail=$fail known=$known"
if [ "$fail" -gt 0 ]; then
	printf 'failed: %s\n' "${failed_names[*]}"
	exit 1
fi
