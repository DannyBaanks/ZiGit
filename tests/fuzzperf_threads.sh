#!/bin/bash
# Full syscall trace of one zigit startup: looks for clone/thread creation.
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
  echo "=== $(basename "$(dirname "$BIN")") : zigit version ==="
  strace -f -o "$R/full.txt" "$BIN" version >/dev/null 2>&1
  echo "  total syscall lines: $(wc -l < "$R/full.txt")"
  echo "  clone/clone3/fork/vfork: $(grep -cE 'clone3?\(|fork\(|vfork\(' "$R/full.txt")"
  echo "  mmap/mprotect: $(grep -cE 'mmap\(|mprotect\(' "$R/full.txt")"
  echo "  brk: $(grep -c 'brk(' "$R/full.txt")"
  echo "  --- distinct syscalls ---"
  grep -oE '^[0-9]+ +[a-z_0-9]+\(' "$R/full.txt" | sed 's/.* //' | sort | uniq -c | sort -rn | head -20
done
