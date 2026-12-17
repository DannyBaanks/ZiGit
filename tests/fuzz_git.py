#!/usr/bin/env python3
"""Differential fuzz of the object reader against git.

Builds a small history with git, then for each iteration overwrites one loose object
file with a mutated version (mutated zlib bytes, or a rewritten inflated header/payload
recompressed) and runs `cat-file -t / -s / -p` with git and with zigit.

Rules (zigit may be stricter than git, never looser or different):
  both succeed          -> stdout must be identical
  zigit ok, git fails   -> BUG (zigit accepted something git rejects)
  git ok, zigit fails   -> allowed only for the documented stricter classes below;
                           any other zigit error is a BUG
  both fail             -> fine (messages are not compared)

Usage: tests/fuzz_git.py ZIGIT [ITERATIONS] [SEED]
Exit 1 if any BUG; failing inputs are kept under $ZIGIT_FUZZ_KEEP (default ./fuzz-failures).
"""
import os
import random
import shutil
import subprocess
import sys
import tempfile
import zlib
from collections import Counter

ZIGIT = os.path.realpath(sys.argv[1])
ITERS = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else 20261217
KEEP = os.environ.get("ZIGIT_FUZZ_KEEP", "fuzz-failures")

# zigit stderr fragment -> documented stricter-than-git class (CAPABILITIES.md, "Divergencias conocidas")
STRICTER = {
    "hash mismatch": "content does not match its name",
    "SizeMismatch": "payload length differs from header",
    # git streams blobs for `cat-file -p` / `cat-file blob` and never looks past the zlib end.
    "garbage at end of loose object": "bytes after the zlib stream",
}

ENV = dict(os.environ, LC_ALL="C", TZ="UTC", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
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
    if choice == 0:  # flip bits in the compressed stream
        b = bytearray(original)
        for _ in range(rng.randint(1, 3)):
            b[rng.randrange(len(b))] ^= 1 << rng.randrange(8)
        return bytes(b), "zflip"
    if choice == 1:  # truncate or extend the compressed stream
        if rng.random() < 0.5:
            return original[: rng.randrange(len(original))], "ztrunc"
        return original + bytes(rng.randrange(256) for _ in range(rng.randint(1, 8))), "ztrail"
    nul = raw.index(b"\0")
    hdr, payload = raw[:nul], raw[nul + 1:]
    kind, _, size = hdr.partition(b" ")
    if choice == 2:  # lie about the size
        delta = rng.choice([-2, -1, 1, 2, 1000])
        hdr = kind + b" " + str(max(0, int(size) + delta)).encode()
        tag = "size"
    elif choice == 3:  # odd size spellings
        hdr = kind + b" " + rng.choice([b"0" + size, b"+" + size, size + b" ", b" " + size, b"", b"-1",
                                        b"18446744073709551616", size + b"\t"])
        tag = "sizefmt"
    elif choice == 4:  # odd type names / separators
        hdr = rng.choice([b"BLOB", b"blob ", b"blobx", b"tag" + b"  ", b"", b"commit\x01", b"tree"]) + b" " + size
        tag = "kind"
    elif choice == 5:  # edit the payload, keep the header consistent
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
    else:  # bytes after the payload but inside the stream
        payload = payload + bytes(rng.randrange(256) for _ in range(rng.randint(1, 4)))
        tag = "extra"
    return zlib.compress(hdr + b"\0" + payload, rng.choice([0, 1, 6, 9])), tag


def main():
    rng = random.Random(SEED)
    root = tempfile.mkdtemp(prefix="zigit-fuzzgit.")
    stats, stricter, bugs = Counter(), Counter(), []
    try:
        repos = {}
        for fmt in ("sha1", "sha256"):
            path = os.path.join(root, fmt)
            repos[fmt] = (path, build_repo(path, fmt))
        for i in range(ITERS):
            fmt = "sha1" if i % 2 == 0 else "sha256"
            repo, oids = repos[fmt]
            oid = rng.choice(oids)
            p = obj_path(repo, oid)
            with open(p, "rb") as f:
                original = f.read()
            data, how = mutate(rng, original)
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
                        os.makedirs(KEEP, exist_ok=True)
                        name = f"{len(bugs):03d}-{fmt}-{how}-{opt[1]}.zobj"
                        with open(os.path.join(KEEP, name), "wb") as f:
                            f.write(data)
                        bugs.append(f"{name}: {verdict} (git rc={g[0]} zigit rc={z[0]}) "
                                    f"git:{g[2][:120]!r} zigit:{z[2][:120]!r} "
                                    f"git out:{g[1][:60]!r} zigit out:{z[1][:60]!r}")
            finally:
                with open(p, "wb") as f:
                    f.write(original)
                os.chmod(p, 0o444)
    finally:
        shutil.rmtree(root)

    print(f"fuzz_git seed={SEED} inputs={ITERS} checks={sum(stats.values())} "
          f"same={stats['same']} stricter={stats['stricter']} bugs={stats['BUG']}")
    for cls, n in sorted(stricter.items()):
        print(f"  stricter ({cls}): {n}")
    for b in bugs[:30]:
        print("  " + b)
    sys.exit(1 if bugs else 0)


if __name__ == "__main__":
    main()
