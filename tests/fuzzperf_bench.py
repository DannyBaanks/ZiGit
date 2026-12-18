#!/usr/bin/env python3
"""Micro-attribution bench for tests/fuzz_git.py (swarm/fuzzperf clone only).

Measures, per component, wall time AND child CPU time (user+sys via
resource.getrusage(RUSAGE_CHILDREN) deltas). CPU time is the robust metric when
the machine is loaded: it does not inflate with contention the way wall does.

Components:
  spawn-true     subprocess.run(["/bin/true"])            -> pure fork/exec+wait cost
  spawn-git      git cat-file -t <oid>                   -> oracle process
  spawn-zigit    zigit cat-file -t <oid>                 -> zigit process
  mutate         zlib.decompress + mutate() + recompress -> harness CPU
  write          open/write/chmod the loose object       -> filesystem cost
  compare        bytes equality + Counter update         -> harness CPU

Usage: tests/fuzzperf_bench.py ZIGIT [N] [SEED]
"""
import os
import random
import resource
import shutil
import subprocess
import sys
import tempfile
import time
import zlib
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fuzz_git as F  # noqa: E402  (reuse the exact fixture + mutate code)

ZIGIT = os.path.realpath(sys.argv[1])
N = int(sys.argv[2]) if len(sys.argv) > 2 else 100
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else 1


def cpu():
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_utime + r.ru_stime


def faults():
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_minflt + r.ru_majflt


def timed(fn):
    """Return (wall_s, child_cpu_s, child_faults) for one call of fn()."""
    c0, f0, w0 = cpu(), faults(), time.perf_counter()
    fn()
    return time.perf_counter() - w0, cpu() - c0, faults() - f0


def pct(xs, p):
    if not xs:
        return 0.0
    s = sorted(xs)
    return s[min(len(s) - 1, int(round(p / 100.0 * (len(s) - 1))))]


def report(name, walls, cpus, flts):
    print(f"{name:14s} n={len(walls):4d} "
          f"wall p50={pct(walls, 50) * 1e3:8.3f}ms p95={pct(walls, 95) * 1e3:8.3f}ms "
          f"mean={sum(walls) / len(walls) * 1e3:8.3f}ms | "
          f"cpu mean={sum(cpus) / len(cpus) * 1e3:8.3f}ms | "
          f"faults/iter={sum(flts) / len(flts):7.1f}")


def main():
    root = tempfile.mkdtemp(prefix="zigit-fuzzbench.")
    try:
        t0 = time.perf_counter()
        c0 = cpu()
        repos = {}
        for fmt in ("sha1", "sha256"):
            path = os.path.join(root, fmt)
            repos[fmt] = (path, F.build_repo(path, fmt))
        print(f"fixture build: wall={time.perf_counter() - t0:.3f}s cpu={cpu() - c0:.3f}s "
              f"(one-time, amortised over all checks)")

        rng = random.Random(SEED)
        # Pre-generate the same input stream the serial harness would use.
        items = []
        for i in range(N):
            fmt = "sha1" if i % 2 == 0 else "sha256"
            repo, oids = repos[fmt]
            oid = rng.choice(oids)
            p = F.obj_path(repo, oid)
            with open(p, "rb") as f:
                original = f.read()
            data, how = F.mutate(rng, original)
            items.append((fmt, repo, oid, original, data, how))

        acc = {k: ([], [], []) for k in
               ("spawn-true", "spawn-git", "spawn-zigit", "mutate", "write", "compare")}

        def add(k, t):
            acc[k][0].append(t[0])
            acc[k][1].append(t[1])
            acc[k][2].append(t[2])

        for (fmt, repo, oid, original, data, how) in items:
            add("spawn-true", timed(lambda: subprocess.run(["/bin/true"], capture_output=True)))
            add("spawn-git", timed(lambda: F.run(["git", "cat-file", "-t", oid], repo)))
            add("spawn-zigit", timed(lambda: F.run([ZIGIT, "cat-file", "-t", oid], repo)))

            def do_mutate():
                F.mutate(random.Random(SEED), original)
            add("mutate", timed(do_mutate))

            p = F.obj_path(repo, oid)

            def do_write():
                os.chmod(p, 0o644)
                with open(p, "wb") as f:
                    f.write(data)
                with open(p, "wb") as f:
                    f.write(original)
                os.chmod(p, 0o444)
            add("write", timed(do_write))

            def do_compare():
                g = F.run(["git", "cat-file", "-t", oid], repo)
                z = F.run([ZIGIT, "cat-file", "-t", oid], repo)
                st = Counter()
                st["same" if g[1] == z[1] else "diff"] += 1
            add("compare", timed(do_compare))

        print()
        for k in ("spawn-true", "spawn-git", "spawn-zigit", "mutate", "write", "compare"):
            report(k, *acc[k])
    finally:
        shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    main()
