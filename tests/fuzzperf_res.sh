#!/bin/bash
# Per-run resource profile of one zigit invocation: faults, RSS, CPU.
set -u
cd "$(dirname "$0")/.." || exit 1
CLONE=$PWD
TMP=$CLONE/.zig-cache/fuzzperf/tmp
mkdir -p "$TMP"
R=$(mktemp -d -p "$TMP" XXXXXX)
git init -q --object-format=sha1 "$R/r" || exit 1
OID=$(printf 'hello\n' | git -C "$R/r" hash-object -w --stdin)
cd "$R/r" || exit 1
for b in "$@"; do
  case "$b" in /*) BIN=$b ;; *) BIN=$CLONE/$b ;; esac
  echo "=== $(basename "$(dirname "$BIN")") ($(stat -c%s "$BIN") bytes) ==="
  /usr/bin/time -f '  wall=%es user=%Us sys=%Ss maxrss=%MkB minflt=%R majflt=%F' \
    "$BIN" cat-file -t "$OID" 2>&1 | sed 's/^/  /'
  echo "  --- section sizes ---"
  size -A "$BIN" 2>/dev/null | awk '$1==".text"||$1==".data"||$1==".bss"||$1==".rodata"{printf "  %-10s %s\n",$1,$2}'
done
