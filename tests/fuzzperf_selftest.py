#!/usr/bin/env python3
"""Negative controls for tests/fuzz_git_fast.py. Usage: tests/fuzzperf_selftest.py ZIGIT
1. a wrapper that corrupts `cat-file -s` output must make every executor/mode report bugs (exit 1);
2. the aggregator must reject a duplicated id, a missing id and an out-of-range id."""
import os, subprocess, sys, tempfile, importlib.util
here = os.path.dirname(os.path.abspath(__file__)); zigit = os.path.realpath(sys.argv[1]); fail = 0

with tempfile.TemporaryDirectory() as d:
    wrap = os.path.join(d, "zigit-bad")
    open(wrap, "w").write(f'#!/bin/bash\nout=$("{zigit}" "$@"); rc=$?\nif [ "$2" = "-s" ] && [ $rc = 0 ]; then echo $((out+1)); else printf %s "$out"; [ -n "$out" ] && echo; fi\nexit $rc\n')
    os.chmod(wrap, 0o755)
    for ex in ("process", "thread"):
        for mode in ("slices", "stream"):
            p = subprocess.run([sys.executable, os.path.join(here, "fuzz_git_fast.py"), wrap, "300", "1", "4", ex, mode],
                               capture_output=True, text=True, env=dict(os.environ, ZIGIT_FUZZ_KEEP=os.path.join(d, "keep")))
            m = (p.stdout.splitlines() or [""])[0]
            ok = p.returncode == 1 and "bugs=0" not in m
            fail += not ok
            print(("ok   " if ok else "FAIL ") + f"injected bug detected: {ex}/{mode}: rc={p.returncode} {m[-60:]}")

sys.argv = ["x", "/bin/true", "10"]
spec = importlib.util.spec_from_file_location("ffast", os.path.join(here, "fuzz_git_fast.py"))
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
from collections import Counter
res = lambda ids: (Counter(), Counter(), [], [(i, 1) for i in ids], 0)
for label, ids, want in (("complete", range(10), 0), ("missing id", [i for i in range(10) if i != 4], 1),
                         ("duplicated id", list(range(10)) + [3], 1), ("out of range id", list(range(10)) + [99], 1)):
    a = m.Aggregator(10); a.add(res(ids)); errs = a.finish() + a.errors
    ok = (len(set(errs)) > 0) == bool(want); fail += not ok
    print(("ok   " if ok else "FAIL ") + f"aggregator {label}: {sorted(set(errs))[:1]}")
sys.exit(1 if fail else 0)
