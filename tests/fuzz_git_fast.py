#!/usr/bin/env python3
"""Parallel variant of tests/fuzz_git.py (F4 prototype, swarm/fuzzperf clone only).

Oracle-preserving changes vs fuzz_git.py:
  - identical mutation stream: the master process runs the same rng/mutate()
    sequence for every input index, so input i is byte-identical to the serial
    harness regardless of worker count;
  - each check still spawns a fresh `git cat-file` and a fresh zigit with the
    same argv, env, cwd and timeout; verdict logic is copied verbatim;
  - workers only add concurrency: worker w owns a private copy of the fixture
    repo (built once by git, then copied), so object-file mutation is exclusive.

Usage: tests/fuzz_git_fast.py ZIGIT [ITERATIONS] [SEED] [WORKERS]
Exit 1 if any BUG; failing inputs kept under $ZIGIT_FUZZ_KEEP (default ./fuzz-failures).
"""
import os
import random
import shutil
import subprocess
import sys
import tempfile
import zlib
from collections import Counter
from concurrent.futures import ProcessPoolExecutor

ZIGIT = os.path.realpath(sys.argv[1])
ITERS = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else 20261217
WORKERS = int(sys.argv[4]) if len(sys.argv) > 4 else 4
KEEP = os.environ.get("ZIGIT_FUZZ_KEEP", "fuzz-failures")

STRICTER = {
    "hash mismatch": "content does not match its name",
    "SizeMismatch": "payload length differs from header",
    "garbage at end of loose object": "bytes after the zlib stream",
}

# Minimal spawn environment (F4): the serial harness inherits the whole desktop
# session env (~114 vars). zigit 0.16 takes ~16.6ms/run with that env vs ~1.8ms
# with a minimal one, because std.process.Init always builds an Environ.Map
# (per-var allocations) under the DebugAllocator in Debug builds. cat-file on
# loose objects depends on none of the dropped variables, so the oracle is
# unchanged: same argv, same cwd, same repo, same verdict logic.
ENV_KEYS = ("PATH", "LANG", "LC_ALL", "TZ", "HOME",
            "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL",
            "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_AUTHOR_DATE",
            "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_COMMITTER_DATE")
ENV = {k: os.environ[k] for k in ENV_KEYS if k in os.environ}
ENV.update(LC_ALL="C", TZ="UTC", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
           GIT_AUTHOR_NAME="A", GIT_AUTHOR_EMAIL="a@e", GIT_AUTHOR_DATE="1112911993 -0700",
           GIT_COMMITTER_NAME="C", GIT_COMMITTER_EMAIL="c@e", GIT_COMMITTER_DATE="1112912053 -0700")
for k in ("GIT_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_INDEX_FILE"):
    ENV.pop(k, None)


def run(cmd, cwd, stdin=None):
    p = subprocess.run(cmd, cwd=cwd, env=ENV, input=stdin, capture_output=True, timeout=30)
    return p.returncode, p.stdout, p.stderr


def build_repo(path, fmt):
    run(["git", "init", "-q", "--object-format=" + fmt, path], "/")
    w = lambda data, t="blob": run(["git", "hash-object", "-w", "-t", t, "--stdin"], path, data)[1].strip().decode()
    b1 = w(b"hello\n")
    b2 = w("ñandú 🦤\n".encode())
    b3 = w(bytes(range(256)) * 3)
    empty = w(b"")
    sub = run(["git", "mktree"], path, f"100644 blob {b2}\tinner.txt\n".encode())[1].strip().decode()
    tr = run(["git", "mktree"], path,
             f"100644 blob {b1}\thello.txt\n040000 tree {sub}\tsub\n100755 blob {b3}\trun.sh\n100644 blob {empty}\te\n".encode())[1].strip().decode()
    c1 = run(["git", "commit-tree", tr, "-m", "first"], path)[1].strip().decode()
    c2 = run(["git", "commit-tree", tr, "-p", c1, "-m", "second"], path)[1].strip().decode()
    tag = w(f"object {c2}\ntype commit\ntag v1\ntagger T <t@e> 1 +0000\n\nrelease\n".encode(), "tag")
    oids = [b1, b2, b3, empty, sub, tr, c1, c2, tag]
    assert all(oids), f"fixture build failed: {oids}"
    return oids


def obj_path(repo, oid):
    return os.path.join(repo, ".git", "objects", oid[:2], oid[2:])


def mutate(rng, original):
    raw = zlib.decompress(original)
    choice = rng.randrange(7)
    if choice == 0:
        b = bytearray(original)
        for _ in range(rng.randint(1, 3)):
            b[rng.randrange(len(b))] ^= 1 << rng.randrange(8)
        return bytes(b), "zflip"
    if choice == 1:
        if rng.random() < 0.5:
            return original[: rng.randrange(len(original))], "ztrunc"
        return original + bytes(rng.randrange(256) for _ in range(rng.randint(1, 8))), "ztrail"
    nul = raw.index(b"\0")
    hdr, payload = raw[:nul], raw[nul + 1:]
    kind, _, size = hdr.partition(b" ")
    if choice == 2:
        delta = rng.choice([-2, -1, 1, 2, 1000])
        hdr = kind + b" " + str(max(0, int(size) + delta)).encode()
        tag = "size"
    elif choice == 3:
        hdr = kind + b" " + rng.choice([b"0" + size, b"+" + size, size + b" ", b" " + size, b"", b"-1",
                                        b"18446744073709551616", size + b"\t"])
        tag = "sizefmt"
    elif choice == 4:
        hdr = rng.choice([b"BLOB", b"blob ", b"blobx", b"tag" + b"  ", b"", b"commit\x01", b"tree"]) + b" " + size
        tag = "kind"
    elif choice == 5:
        p = bytearray(payload)
        if p:
            for _ in range(rng.randint(1, 4)):
                op = rng.randrange(3)
                i = rng.randrange(len(p))
                if op == 0:
                    p[i] = rng.randrange(256)
                elif op == 1:
                    del p[i]
                else:
                    p.insert(i, rng.choice(b" \0\n<>0123456789abcdef"))
        payload = bytes(p)
        hdr = kind + b" " + str(len(payload)).encode()
        tag = "payload"
    else:
        payload = payload + bytes(rng.randrange(256) for _ in range(rng.randint(1, 4)))
        tag = "extra"
    return zlib.compress(hdr + b"\0" + payload, rng.choice([0, 1, 6, 9])), tag


def gen_inputs(root, iters, seed):
    """Master: replay the exact serial rng stream; return per-input work items."""
    rng = random.Random(seed)
    repos = {}
    for fmt in ("sha1", "sha256"):
        path = os.path.join(root, fmt)
        repos[fmt] = (path, build_repo(path, fmt))
    items = []
    for i in range(iters):
        fmt = "sha1" if i % 2 == 0 else "sha256"
        repo, oids = repos[fmt]
        oid = rng.choice(oids)
        p = obj_path(repo, oid)
        with open(p, "rb") as f:
            original = f.read()
        data, how = mutate(rng, original)
        items.append((i, fmt, repo, oid, original, data, how))
    return items, repos


def worker(args):
    """Runs a contiguous slice of pre-generated items against a private repo copy."""
    wid, root, slice_ = args
    repos = {}
    for fmt in ("sha1", "sha256"):
        src = os.path.join(root, fmt)
        dst = os.path.join(root, f"w{wid}-{fmt}")
        shutil.copytree(src, dst)
        repos[fmt] = dst
    stats, stricter, bugs = Counter(), Counter(), []
    for (i, fmt, _src_repo, oid, original, data, how) in slice_:
        repo = repos[fmt]
        p = obj_path(repo, oid)
        os.chmod(p, 0o644)
        with open(p, "wb") as f:
            f.write(data)
        try:
            for opt in ("-t", "-s", "-p"):
                g = run(["git", "cat-file", opt, oid], repo)
                z = run([ZIGIT, "cat-file", opt, oid], repo)
                if g[0] == 0 and z[0] == 0:
                    verdict = "same" if g[1] == z[1] else "BUG: stdout differs"
                elif g[0] != 0 and z[0] != 0:
                    verdict = "same"
                elif z[0] == 0:
                    verdict = "BUG: zigit accepted what git rejects"
                else:
                    cls = next((c for frag, c in STRICTER.items() if frag.encode() in z[2]), None)
                    verdict = "stricter" if cls else "BUG: zigit rejected with an undocumented error"
                    if cls:
                        stricter[cls] += 1
                stats[verdict.split(":")[0]] += 1
                if verdict.startswith("BUG"):
                    name = f"{i:05d}-{fmt}-{how}-{opt[1]}.zobj"
                    with open(os.path.join(KEEP, name), "wb") as f:
                        f.write(data)
                    bugs.append(f"{name}: {verdict} (git rc={g[0]} zigit rc={z[0]}) "
                                f"git:{g[2][:120]!r} zigit:{z[2][:120]!r} "
                                f"git out:{g[1][:60]!r} zigit out:{z[1][:60]!r}")
        finally:
            with open(p, "wb") as f:
                f.write(original)
            os.chmod(p, 0o444)
    for fmt in ("sha1", "sha256"):
        shutil.rmtree(repos[fmt], ignore_errors=True)
    return stats, stricter, bugs


def main():
    root = tempfile.mkdtemp(prefix="zigit-fuzzfast.")
    os.makedirs(KEEP, exist_ok=True)
    stats, stricter, bugs = Counter(), Counter(), []
    try:
        items, repos = gen_inputs(root, ITERS, SEED)
        n = max(1, WORKERS)
        slices = [(w, root, items[w::n]) for w in range(n)]
        with ProcessPoolExecutor(max_workers=n) as ex:
            for s, st, b in ex.map(worker, slices):
                stats += s
                stricter += st
                bugs.extend(b)
    finally:
        shutil.rmtree(root, ignore_errors=True)

    print(f"fuzz_git_fast seed={SEED} inputs={ITERS} checks={sum(stats.values())} workers={WORKERS} "
          f"same={stats['same']} stricter={stats['stricter']} bugs={stats['BUG']}")
    for cls, c in sorted(stricter.items()):
        print(f"  stricter ({cls}): {c}")
    for b in bugs[:30]:
        print("  " + b)
    sys.exit(1 if bugs else 0)


if __name__ == "__main__":
    main()
