#!/usr/bin/env python3
"""Compare index-pack acceptance and complete indexes for synthetic pack mutations."""
import hashlib
import os
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile
import zlib

exe = str(Path(sys.argv[1]).resolve())
iterations = int(sys.argv[2]) if len(sys.argv) > 2 else 100
rng = random.Random(int(sys.argv[3]) if len(sys.argv) > 3 else 20261217)
env = dict(os.environ, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY"):
    env.pop(key, None)


def mutate(buf):
    pos = rng.randrange(len(buf))
    return buf[:pos] + bytes([buf[pos] ^ (1 << rng.randrange(8))]) + buf[pos+1:]


def fixture(algo, i):
    def digest(b):
        return hashlib.new(algo, b).digest()
    base = b"abcdef"
    ref = digest(b"blob 6\0" + base)
    literal = b"\x36" + zlib.compress(base)
    delta = b"\x06\x07\x90\x06\x01Z"
    mode = i % 11
    if mode == 1:
        delta = mutate(delta)
    if mode == 2:
        delta = delta[:rng.randrange(1, len(delta))]
    if mode == 3:
        delta += rng.randbytes(2)
    ofs = bytes([0x60 | len(delta), len(literal)])
    if mode == 4:
        ofs = ofs[:1] + bytes([rng.choice([0, 1, 127])])
    entry = ofs + zlib.compress(delta)
    body = literal + entry
    if mode == 5:
        body = bytes([0x70 | len(delta)]) + ref + zlib.compress(delta) + literal
    if mode == 6:
        body = mutate(body)
    if mode == 7:
        body = literal + b"\x76" + bytes(len(ref)) + zlib.compress(delta)
    if mode == 10:
        # Two one-byte blobs whose delta programs require one another.
        def depends_on(a, b):
            return b"\x74" + digest(b"blob 1\0" + a) + zlib.compress(b"\x01\x01\x01" + b)
        body = depends_on(b"A", b"B") + depends_on(b"B", b"A")
    data = b"PACK" + struct.pack(">II", rng.choice([2, 3]), 2) + body
    data += digest(data)
    if mode == 8:
        data = data[:rng.randrange(len(data))]
    if mode == 9:
        data = mutate(data)
    return data


def index(root, binary, name):
    idx = root / (name + ".idx")
    rev = root / (name + ".rev")
    idx.unlink(missing_ok=True)
    rev.unlink(missing_ok=True)
    p = subprocess.run([binary, "index-pack", "-o", idx.name, "input.pack"],
                       cwd=root, env=env, timeout=10, capture_output=True)
    assert p.returncode in (0, 1, 128), (binary, p.returncode, p.stderr)
    if p.returncode:
        return None
    return p.stdout, idx.read_bytes(), rev.read_bytes()


for algo in ("sha1", "sha256"):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        subprocess.run(["git", "init", "-q", "--object-format=" + algo],
                       cwd=root, env=env, check=True)
        accepted = 0
        for i in range(iterations):
            data = fixture(algo, i)
            (root / "input.pack").write_bytes(data)
            git = index(root, "git", "oracle")
            zig = index(root, exe, "actual")
            assert git == zig, (algo, i, data.hex(), bool(git), bool(zig))
            accepted += git is not None
        print(f"{algo}: accepted={accepted} rejected={iterations-accepted}")
