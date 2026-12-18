#!/bin/bash
# strace syscall profile of one zigit cat-file -t (Debug vs ReleaseFast).
set -u
cd "$(dirname "$0")/.." || exit 1
CLONE=$PWD
TMP=$CLONE/.zig-cache/fuzzperf/tmp
mkdir -p "$TMP"
R=$(mktemp -d -p "$TMP" XXXXXX)
git init -q --object-format=sha1 "$R/r" || exit 1
OID=$(printf 'hello\n' | git -C "$R/r" hash-object -w --stdin)
echo "oid=$OID"
cd "$R/r" || exit 1
for b in "$@"; do
  case "$b" in /*) BIN=$b ;; *) BIN=$CLONE/$b ;; esac
  echo "=== strace -c $BIN ==="
  strace -c -f -o "$R/$(basename "$(dirname "$BIN")").txt" "$BIN" cat-file -t "$OID"
  echo "--- top syscalls ---"
  head -18 "$R/$(basename "$(dirname "$BIN")").txt"
  echo "--- network syscalls (socket/connect/sendto/recvfrom/getaddrinfo) ---"
  grep -E 'socket|connect|sendto|recvfrom|bind|listen|accept' "$R/$(basename "$(dirname "$BIN")").txt" || echo "  NONE"
done
