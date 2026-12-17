#!/usr/bin/env bash
# BENCH_RUNS=5 zig build bench -Doptimize=ReleaseFast -- after
source tests/bench-fixture.sh
runs=${BENCH_RUNS:-5}
label=${1:-local}
[[ $label =~ ^[a-zA-Z0-9_-]+$ && $runs =~ ^[1-9][0-9]*$ ]]
export GIT_OPTIONAL_LOCKS=0
git init -q -b main history
python3 - <<'PY' | git -C history fast-import --quiet
for i in range(20000):
    print('commit refs/heads/main')
    print('committer Tester <test@example.org>', 1600000000+i, '+0000')
    print('data <<END\nrevision', i, '\nEND')
    if i % 10 == 0:
        print('M 100644 inline counter\ndata <<END\n', i, '\nEND')
    if i == 19990:
        print('M 100644 inline long.txt\ndata <<END')
        for j in range(1500):
            print('benchmark line', j)
        print('END')
    print()
PY
git -C history reset --hard -q
git -C history commit-graph write --reachable
du -sk history
python3 -u - "$root" "$z" "$runs" "$label" <<'PY'
import os, resource, statistics, subprocess, sys, time
root, z, runs, label = sys.argv[1:]
timer = ['/usr/bin/time','-v','-o',os.path.abspath('timing')] if os.access('/usr/bin/time',os.X_OK) else []
with open(f'{root}/.zig-cache/{label}.tsv','w') as log:
    def emit(*row):
        print(*row, sep='\t')
        print(*row, sep='\t', file=log, flush=True)
    emit('repo','command','tool','median_ms','max_KiB','samples_ms')
    for repo, cwd, path, pattern in [('checkout',root,'src/refs.zig','const'),('history','history','long.txt','benchmark')]:
        for cmd in ['status','log -n 1000','log --oneline','rev-list --all --count','diff HEAD~50',
                    'ls-files','show HEAD','blame '+path,'grep '+pattern,'cat-file --batch-all-objects --batch-check']:
            if os.getenv('BENCH_FILTER','') not in repo+' '+cmd:
                continue
            for tool in ['git', z]:
                # getrusage reports the largest child so far. Start a fresh
                # parent per group to isolate that maximum from other commands.
                if not timer:
                    pid = os.fork()
                    if pid:
                        if os.waitpid(pid, 0)[1]:
                            sys.exit(1)
                        continue
                samples, peaks = [], []
                for _ in range(int(runs)):
                    start = time.monotonic_ns()
                    subprocess.run(timer+[tool]+cmd.split(),cwd=cwd,stdout=subprocess.DEVNULL,check=True)
                    samples.append(round((time.monotonic_ns()-start)/1e6,3))
                    if timer:
                        with open('timing') as f:
                            peaks.append(next(int(l.split()[-1]) for l in f if 'Maximum resident' in l))
                    else:
                        peaks.append(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
                emit(repo,cmd,os.path.basename(tool),statistics.median(samples),max(peaks),*samples)
                if not timer:
                    sys.exit(0)
PY
