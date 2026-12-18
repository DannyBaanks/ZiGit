#!/usr/bin/env python3
"""Concurrency sweep for tests/fuzz_git_fast.py. One variable at a time, same binary/seed/inputs/oracle.

Usage: tests/fuzzperf_sweep.py ZIGIT OUT.tsv [--seed 1] [--inputs 10000]
           [--points process:slices:1,process:slices:4,thread:stream:64,...] [--order asc,desc]
           [--cap 4G] [--quiet-load 5]

Each point runs inside its own systemd scope with a memory cap. The memory number is the cgroup's
memory.peak, which covers the coordinator, interpreters, git/zigit children and page cache charged to it
(a single process's max RSS does not). An OOM kill, a nonzero exit, any bug/timeout/aggregator error or a
verdict that differs from the other points makes the row invalid: a partial run never wins.
Before each point it waits (up to 180 s) for the host load to fall under --quiet-load; if it does not,
the row is marked noisy instead of being silently trusted.
"""
import argparse
import os
import re
import resource
import subprocess
import sys
import time

here = os.path.dirname(os.path.abspath(__file__))
INNER = r'''python3 "$0" "$@"; rc=$?; cg=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
echo "CG peak=$(cat $cg/memory.peak 2>/dev/null) swap=$(cat $cg/memory.swap.peak 2>/dev/null) oom=$(sed -n 's/^oom_kill //p' $cg/memory.events 2>/dev/null) pids=$(cat $cg/pids.peak 2>/dev/null)"
exit $rc'''


def load1():
    return float(open("/proc/loadavg").read().split()[0])


def cpu_psi():
    m = re.search(r"some avg10=([\d.]+)", open("/proc/pressure/cpu").read())
    return float(m.group(1)) if m else -1.0


def wait_quiet(limit, tries=36):
    for _ in range(tries):
        if load1() < limit:
            return False
        time.sleep(5)
    return True


def point(zigit, executor, mode, workers, seed, inputs, cap, quiet):
    noisy = wait_quiet(quiet)
    l1, psi = load1(), cpu_psi()
    keep = os.path.join(os.environ.get("TMPDIR", "/tmp"), f"sweep-keep-{os.getpid()}")
    env = dict(os.environ, ZIGIT_FUZZ_KEEP=keep)
    cmd = ["systemd-run", "--user", "--scope", "-q", "-p", "MemoryHigh=" + str(int(0.875 * int(cap[:-1]) * 1024)) + "M",
           "-p", "MemoryMax=" + cap, "nice", "bash", "-c", INNER,
           os.path.join(here, "fuzz_git_fast.py"), zigit, str(inputs), str(seed), str(workers), executor, mode]
    r0 = resource.getrusage(resource.RUSAGE_CHILDREN)
    t0 = time.monotonic()
    p = subprocess.run(cmd, capture_output=True, text=True, env=env)
    wall = time.monotonic() - t0
    r1 = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = (r1.ru_utime + r1.ru_stime) - (r0.ru_utime + r0.ru_stime)
    out = p.stdout
    verdict = re.search(r"fuzz_git_fast seed=.*", out)
    cg = re.search(r"CG peak=(\d*) swap=(\d*) oom=(\d*) pids=(\d*)", out)
    mb = lambda v: round(int(v) / 1048576) if v else -1
    peak, swap, oom, pids = (mb(cg.group(1)), mb(cg.group(2)), cg.group(3) or "?", cg.group(4) or "?") if cg else (-1, -1, "?", "?")
    v = verdict.group(0) if verdict else ""
    core = re.sub(r" workers=\d+| executor=\S+| mode=\S+", "", v)
    why = []
    if p.returncode != 0:
        why.append(f"rc={p.returncode}")
    if oom not in ("0", "?"):
        why.append("OOM")
    if "AGGREGATOR" in out:
        why.append("aggregator")
    if not v:
        why.append("no verdict" + (" (memcap?)" if p.returncode in (137, 143, -9) else ""))
    return dict(executor=executor, mode=mode, workers=workers, wall=wall, cps=inputs * 3 / wall if wall else 0,
                ips=inputs / wall if wall else 0, cpu=cpu, peak=peak, swap=swap, oom=oom, pids=pids, load=l1, psi=psi,
                noisy=int(noisy), core=core, why=",".join(why) or "ok", stderr=p.stderr.strip()[-160:])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("zigit"), ap.add_argument("out")
    ap.add_argument("--seed", type=int, default=1), ap.add_argument("--inputs", type=int, default=10000)
    ap.add_argument("--points", default="process:slices:1,process:slices:2,process:slices:4,process:slices:8,process:slices:12,"
                    "process:slices:16,process:slices:32,process:slices:64,process:slices:128,process:slices:256")
    ap.add_argument("--order", default="asc,desc"), ap.add_argument("--cap", default="4G"), ap.add_argument("--quiet-load", type=float, default=5)
    a = ap.parse_args()
    pts = [(e, m, int(w)) for e, m, w in (x.split(":") for x in a.points.split(","))]
    zigit = os.path.realpath(a.zigit)
    cols = "pass executor mode workers wall_s checks_per_s inputs_per_s cpu_s peak_mb swap_mb oom pids load1 cpu_psi10 noisy status verdict".split()
    rows = []
    with open(a.out, "w") as f:
        f.write("\t".join(cols) + "\n")
        for order in a.order.split(","):
            for e, m, w in (pts if order == "asc" else pts[::-1]):
                r = point(zigit, e, m, w, a.seed, a.inputs, a.cap, a.quiet_load)
                rows.append(r)
                f.write("\t".join(str(x) for x in (order, e, m, w, f"{r['wall']:.2f}", f"{r['cps']:.0f}", f"{r['ips']:.0f}", f"{r['cpu']:.1f}",
                                                    r["peak"], r["swap"], r["oom"], r["pids"], f"{r['load']:.1f}", f"{r['psi']:.1f}",
                                                    r["noisy"], r["why"], r["core"])) + "\n")
                f.flush()
                print(f"{order} {e}:{m}:{w} wall={r['wall']:.1f}s {r['cps']:.0f} checks/s peak={r['peak']}MB load={r['load']:.1f} {r['why']} {r['stderr'][:80]}", flush=True)
    cores = {r["core"] for r in rows if r["why"] == "ok"}
    if len(cores) > 1:
        print("WARNING: valid rows disagree on the verdict counts:", cores, file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
