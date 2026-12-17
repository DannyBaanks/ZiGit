#!/usr/bin/env bash
# BENCH_RUNS=3 zig build bench -Doptimize=ReleaseFast -- after
source tests/bench-fixture.sh
runs=${BENCH_RUNS:-3}
label=${1:-local}
[[ $label =~ ^[a-zA-Z0-9_-]+$ && $runs =~ ^[1-9][0-9]*$ ]]
mkdir -p "$root/docs/f10/bench"
out=$root/docs/f10/bench/$label.tsv
printf 'case\ttool\trun\twall_ms\ttime_wall\tmax_rss_KiB\n' > "$out"
stress
read -r delta depth < delta
old=$(git -C stress rev-list --max-parents=0 HEAD)
tip=$(git -C stress rev-parse HEAD)
# A second remote with one new commit for an incremental local fetch.
git clone -q stress remote
git -C remote commit --allow-empty -qm next
measure() {
    local name=$1 start end
    shift
    start=$EPOCHREALTIME
    /usr/bin/time -v -o ../timing "$tool" "$@" > "../$name.$impl"
    end=$EPOCHREALTIME
    awk -v start="$start" -v end="$end" -v name="$name" -v tool="$impl" -v run="$i" '
        /Elapsed \(wall/ {wall=$NF}
        /Maximum resident/ {printf "%s\t%s\t%d\t%.3f\t%s\t%d\n",name,tool,run,(end-start)*1000,wall,$NF}
    ' ../timing | tee -a "$out"
}
for ((i=1;i<=runs;i++)); do
    for impl in git zigit; do
        tool=git
        [[ $impl == git ]] || tool=$z
        # Refresh the copied index outside the timer, once for both tools.
        cp -a stress work
        (
            cd work
            git update-index --refresh
            measure clean status --porcelain=v2
            measure log log -n 1000
            measure short log -n 1000 --oneline
            measure count rev-list --all --count
            measure diff diff --no-renames "$old" "$tip"
            measure delta cat-file tree "$delta"
            measure fsck fsck --full --strict
            measure checkout checkout -q "$old"
            test "$(git rev-parse HEAD)" = "$old"
            git diff --quiet HEAD
            git checkout -q main
            python3 - <<'PY'
import pathlib
for path in pathlib.Path('files').glob('*/*'):
    with path.open('a') as f:
        f.write('dirty\n')
PY
            measure dirty status --porcelain=v2
            measure add add files
            git write-tree > ../staged.$impl
            git reset -q --hard
            measure fetch fetch "$scratch/remote" main
            test "$(git rev-parse FETCH_HEAD)" = "$(git -C ../remote rev-parse HEAD)"
            measure clone clone "$scratch/stress" ../copy
            test "$(git -C ../copy rev-parse HEAD)" = "$tip"
            git -C ../copy fsck --full --strict
        )
        rm -rf copy work
        for task in gc repack; do
            cp -a stress work
            (
                cd work
                if [[ $task == gc ]]; then measure gc gc
                else measure repack repack -ad; fi
                git fsck --full --strict
            )
            rm -rf work
        done
    done
    for name in clean dirty log short count diff delta staged; do
        cmp "$name.git" "$name.zigit"
    done
done
python3 - "$out" <<'PY'
import csv, statistics, sys
groups = {}
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f, delimiter='\t'):
        groups.setdefault((r['case'], r['tool']), []).append(r)
for key, rows in groups.items():
    print(*key, *(statistics.median(float(r[k]) for r in rows)
                  for k in ('wall_ms', 'max_rss_KiB')))
PY
