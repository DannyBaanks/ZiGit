#!/bin/bash
# Isolate zigit startup cost: env size, page faults, repeated runs.
set -u
cd "$(dirname "$0")/.." || exit 1
CLONE=$PWD
TMP=$CLONE/.zig-cache/fuzzperf/tmp
mkdir -p "$TMP"
R=$(mktemp -d -p "$TMP" XXXXXX)
git init -q --object-format=sha1 "$R/r" || exit 1
OID=$(printf 'hello\n' | git -C "$R/r" hash-object -w --stdin)
cd "$R/r" || exit 1

bench() { # label, n, cmd...
  local label=$1 n=$2; shift 2
  local t0 t1
  t0=$(date +%s%N)
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1; done
  t1=$(date +%s%N)
  echo "  $label: $(( (t1-t0)/n/1000 )) us/run (wall, n=$n)"
}

for b in "$@"; do
  case "$b" in /*) BIN=$b ;; *) BIN=$CLONE/$b ;; esac
  echo "=== $(basename "$(dirname "$BIN")") ==="
  bench "version, full env " 100 "$BIN" version
  bench "version, env -i   " 100 env -i "$BIN" version
  bench "cat-file -t       " 100 "$BIN" cat-file -t "$OID"
  echo "  --- faults for 'version' with full env ---"
  /usr/bin/time -f '  minflt=%R majflt=%F maxrss=%MkB user=%Us sys=%Ss' "$BIN" version 2>&1 >/dev/null | sed 's/^/  /'
  echo "  --- faults for 'version' with env -i ---"
  /usr/bin/time -f '  minflt=%R majflt=%F maxrss=%MkB user=%Us sys=%Ss' env -i "$BIN" version 2>&1 >/dev/null | sed 's/^/  /'
done
