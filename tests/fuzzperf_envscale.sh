#!/bin/bash
# Does zigit startup scale with the number of environment variables?
set -u
cd "$(dirname "$0")/.." || exit 1
CLONE=$PWD
TMP=$CLONE/.zig-cache/fuzzperf/tmp
mkdir -p "$TMP"
R=$(mktemp -d -p "$TMP" XXXXXX)
git init -q --object-format=sha1 "$R/r" || exit 1
cd "$R/r" || exit 1

echo "harness ENV size: $(python3 -c '
import os
env = dict(os.environ, LC_ALL="C", TZ="UTC", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
           GIT_AUTHOR_NAME="A", GIT_AUTHOR_EMAIL="a@e", GIT_AUTHOR_DATE="1112911993 -0700",
           GIT_COMMITTER_NAME="C", GIT_COMMITTER_EMAIL="c@e", GIT_COMMITTER_DATE="1112912053 -0700")
print(len(env), "vars,", sum(len(k)+len(v)+2 for k,v in env.items()), "bytes")')"

for b in "$@"; do
  case "$b" in /*) BIN=$b ;; *) BIN=$CLONE/$b ;; esac
  echo "=== $(basename "$(dirname "$BIN")") ==="
  for n in 0 10 25 50 100 200; do
    # build an env with exactly n synthetic vars
    args=()
    for i in $(seq "$n"); do args+=("V$i=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"); done
    t0=$(date +%s%N)
    for _ in $(seq 50); do env -i "${args[@]}" "$BIN" version >/dev/null 2>&1; done
    t1=$(date +%s%N)
    printf '  %3d vars: %6d us/run\n' "$n" "$(( (t1-t0)/50/1000 ))"
  done
done
