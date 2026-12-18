#!/usr/bin/env python3
"""Aggregate per-shard fuzz_git_fast result lines for CI.

usage: fuzz_ci_summary.py <expected_inputs> <expected_shards> <file>...
Each file holds the single summary line printed by tests/fuzz_git_fast.py.
Exit 0 only if every shard reported, the input total matches, and there are
0 bugs and 0 timeouts. Counts are derived from the lines, never hard-coded.
"""
import re
import sys

KEYS = ("inputs", "checks", "same", "stricter", "bugs", "timeouts", "retries")


def parse(path):
    text = open(path, encoding="utf-8", errors="replace").read()
    m = re.search(r"^fuzz_git_fast seed=(\d+) " + " ".join(rf"{k}=(\d+)" for k in KEYS[:1]) + r".*$", text, re.M)
    if not m:
        return None
    line = m.group(0)
    out = {"seed": int(m.group(1))}
    for k in KEYS:
        mm = re.search(rf"\b{k}=(\d+)", line)
        if not mm:
            return None
        out[k] = int(mm.group(1))
    return out


def main():
    expected_inputs, expected_shards = int(sys.argv[1]), int(sys.argv[2])
    files = sys.argv[3:]
    tot = dict.fromkeys(KEYS, 0)
    seeds, bad = set(), []
    for f in files:
        r = parse(f)
        if r is None:
            bad.append(f"{f}: no summary line")
            continue
        if r["seed"] in seeds:
            bad.append(f"{f}: seed {r['seed']} repeated")
        seeds.add(r["seed"])
        for k in KEYS:
            tot[k] += r[k]
    if len(files) != expected_shards:
        bad.append(f"expected {expected_shards} shards, got {len(files)}")
    if tot["inputs"] != expected_inputs:
        bad.append(f"expected {expected_inputs} inputs, got {tot['inputs']}")
    if tot["bugs"]:
        bad.append(f"{tot['bugs']} BUGS")
    if tot["timeouts"]:
        bad.append(f"{tot['timeouts']} timeouts (not verdicts; rerun the shard)")
    if tot["same"] + tot["stricter"] + tot["bugs"] != tot["checks"]:
        bad.append("same+stricter+bugs != checks")
    print(f"shards={len(files)} inputs={tot['inputs']} checks={tot['checks']} same={tot['same']} "
          f"stricter={tot['stricter']} bugs={tot['bugs']} timeouts={tot['timeouts']} retries={tot['retries']}")
    for b in bad:
        print("FAIL: " + b)
    sys.exit(1 if bad else 0)


main()
