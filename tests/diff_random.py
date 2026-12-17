"""Differential hunk tests. Run from the project root with a binary and count."""
import argparse
import os
from pathlib import Path
import random
import subprocess
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("binary", type=Path)
parser.add_argument("count", type=int, nargs="?", default=500)
parser.add_argument("--seed", type=int, default=43)
parser.add_argument("--algorithm", default="myers")
parser.add_argument("--large", action="store_true", help="stress Myers cost cutoff")
args = parser.parse_args()
rng = random.Random(args.seed)
tokens = ["", "  x", "x", "}", "{", "    foo();", "\tbar", "$abc ", "_fn", " ", "1"]


def sample():
    lines = rng.choices(tokens, k=rng.randrange(80))
    if rng.randrange(3):
        other = lines.copy()
        for _ in range(rng.randrange(1, 16)):
            i = rng.randrange(len(other) + 1)
            other[i:i+rng.randrange(6)] = rng.choices(tokens, k=rng.randrange(6))
    else:
        other = rng.choices(tokens, k=rng.randrange(80))
    for seq, name in [(lines, "before"), (other, "after")]:
        data = "".join(t + "\n" for t in seq)
        if rng.randrange(4) == 0:
            data = data[:-1]
        (work / name).write_bytes(data.encode())


def run(cmd):
    proc = subprocess.run([cmd, "diff", "--no-index", *flags, "before", "after"],
                          cwd=work, capture_output=True, timeout=10)
    return proc.returncode, proc.stdout, proc.stderr


cache = Path(".zig-cache").resolve()
cache.mkdir(exist_ok=True)
os.environ.update(LC_ALL="C", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
                  GIT_CEILING_DIRECTORIES=str(cache))
failed = 0
with tempfile.TemporaryDirectory(dir=cache) as directory:
    work = Path(directory)
    for i in range(args.count):
        if args.large:
            rng.seed(args.seed + i)
            for name in ("before", "after"):
                (work / name).write_text("".join(f"{rng.randrange(14)}\n" for _ in range(900)))
        else:
            sample()
        flags = [f"-U{rng.randrange(5)}", f"--inter-hunk-context={rng.randrange(4)}",
                 f"--diff-algorithm={args.algorithm}"]
        if rng.randrange(4) == 0:
            flags.append("--no-indent-heuristic")
        expected = run("git")
        actual = run(args.binary.resolve())
        if expected != actual or expected[0] not in (0, 1):
            if failed == 0:
                print("case", i, flags)
                for path in work.iterdir():
                    print(path.name, path.read_bytes())
                print("git", expected, "zigit", actual)
            failed += 1
print(f"{args.algorithm} seed={args.seed} pass={args.count-failed} fail={failed}")
raise SystemExit(bool(failed))
