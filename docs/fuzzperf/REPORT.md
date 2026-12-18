# ZiGit fuzz performance investigation (zigit-fuzz-perf-compose)

Branch `swarm/fuzzperf`, clone `ZiGit-fuzzperf`. All numbers below were printed by
the commands listed; raw outputs are in `docs/fuzzperf/raw/` (copies of
`.zig-cache/fuzzperf/raw/`). Machine: 12-core x86_64, NVMe, Zig 0.16.0, git 2.43.0.

## Question

The gate runs 10000 inputs / 30000 checks per seed in ~21 min (~23.8 checks/s).
Where does the time go, and how fast can it get without weakening the oracle?

## TL;DR

- **Bottleneck: zigit process startup, not network.** A `zigit cat-file -t`
  spawn costs ~16.6 ms with the harness's inherited session environment
  (~114 vars) vs ~1.8 ms with a minimal env — ~90% of it is Zig 0.16
  `std.process.Init` building an `Environ.Map` (per-variable allocations) under
  the DebugAllocator, in a **Debug** build. git costs ~1.4 ms/run regardless.
- **Network hypothesis: refuted.** `strace -c` of one `zigit cat-file -t` shows
  zero socket/connect/sendto/recvfrom/bind/listen/accept calls (raw/f1-strace.txt).
- Fixes, all oracle-preserving (same argv, same repo, same verdict logic,
  byte-identical input stream, identical verdict counts at every worker count):
  1. spawn with a minimal env (harness-side, `tests/fuzz_git_fast.py`; or
     zero-code-change `env -i` around the existing gate script),
  2. build zigit with `-Doptimize=ReleaseSafe` for the fuzz stage,
  3. N parallel workers with private repo copies (`tests/fuzz_git_fast.py`).
- **Before/after (10k inputs / 30k checks, seed 20261217, idle machine):**
  serial Debug full-env 9:26.58 (53.1 checks/s) → fast harness, minimal env,
  4 workers, ReleaseSafe **0:15.64 (1918 checks/s)** — **~36×**.
  (The gate's observed 23.8 checks/s was measured while the machine was loaded;
  the same serial harness on the idle machine gives 53.1 checks/s.)

## F0 — Reproduction

zigit binary: Debug build, sha1 `96a48d4b836fb83c91465cf11185ea64e6031ccf`
(restored at the end; ReleaseSafe variant was `d723b799…`, rebuilt only for
measurement). git 2.43.0 oracle. Seed 20261217.

| run | wall | user+sys CPU | max RSS | checks/s |
|---|---|---|---|---|
| serial `fuzz_git.py` 500 inputs (loaded, load avg ~19) | 6:38.14 | 27.65 s | 15.1 MB | 3.8 (wall, contended) |
| serial 10000 inputs (idle) | 9:26.58 | 570.2 s | 15.6 MB | **53.1** |

Verdicts: 10000 inputs → `same=27213 stricter=2787 bugs=0` in every
configuration measured (serial, fast w1/w2/w4/w6, min-env, ReleaseSafe) — the
fast harness reproduces the serial verdict counts exactly.

Per-check latency (loaded machine, `tests/fuzzperf_bench.py`, n=200,
raw/f1-bench-200.txt): git+zigit spawn pair p50=17.76 ms p95=19.30 ms
p99=21.06 ms max=22.17 ms (also recorded earlier in .zig-cache/percheck.txt).

## F1 — Attribution

`tests/fuzzperf_bench.py` (n=200, child CPU via getrusage), raw/f1-bench-200.txt:

| component | wall p50 | child CPU mean | faults/iter |
|---|---|---|---|
| spawn `/bin/true` (pure fork/exec) | 0.82 ms | 0.65 ms | 57 |
| spawn `git cat-file -t` | 1.36 ms | 1.20 ms | 157 |
| spawn `zigit cat-file -t` (Debug, full env) | **15.96 ms** | **15.85 ms** | **812** |
| mutate (zlib, harness) | 0.03 ms | ~0 | 0 |
| write loose object (fs) | p50 20 ms, p95 1313 ms (writeback under load) | ~0 | 0 |
| compare (2 spawns + compare) | 18.18 ms | 17.98 ms | 969 |

Per check the harness spawns one git + one zigit: ~1.2 + ~16 = ~17 ms ≈ the
observed ~19 ms/check. **zigit startup is ~93% of the pair.** The cost is CPU
(wall ≈ CPU), not I/O: 812 minor faults per zigit run vs 157 for git.

Startup isolation (raw/f2-startup.txt, raw/f2-envscale.txt):

- `zigit version`, full env: 16676 µs/run; `env -i`: **1592 µs/run** (10×).
- `zigit cat-file -t`: 16587 µs full env vs **1793 µs** `env -i`.
- Scaling with synthetic env vars: 0 vars 1420 µs → 10 vars 15228 µs →
  200 vars 17726 µs. The cost appears as soon as the env is non-empty and
  grows slowly with var count — consistent with a per-variable map build plus
  a fixed Debug-allocator/leak-check cost, not with any network lookup.
- `git cat-file -t` under the same full env: 1723 µs/run.

Static root cause: `src/main.zig` uses `pub fn main(init: std.process.Init)`.
In Zig 0.16 `std.start.callMain` then always runs
`std.process.Environ.createMap(...)` (hash map with one allocation per
variable, `std/process/Environ.zig`) and, in Debug builds,
`use_debug_allocator = true` (std/start.zig:690), i.e. every allocation goes
through `DebugAllocator` with leak detection. `strace -f` of `zigit version`
shows only 68 syscall lines, 0 clone/fork, no brk (raw/f2-threads.txt) — the
time is userspace, in the allocator and map construction.

Network: **none**. raw/f1-strace.txt: no socket/connect/sendto/recvfrom/bind/
listen/accept in a full `zigit cat-file -t` run. F3 (network lab) is therefore
not needed.

## F2 — Comparisons

| configuration (10k inputs / 30k checks unless noted) | wall | checks/s |
|---|---|---|
| serial, Debug, full env (baseline "before") | 9:26.58 | 53.1 |
| serial, Debug, `env -i` wrapper (no code change) | 8:44.93 | 57.2 |
| fast harness w1, Debug, minimal env | 8:47.59 | 56.9 |
| fast harness w2, Debug, minimal env | 5:26.35 | 92.0 |
| fast harness w4, Debug, minimal env | 2:10.80 | 229.7 |
| fast harness w6, Debug, minimal env | 1:37.90 |306.4 |
| serial, ReleaseSafe, full env | 1:20.71 | 371.8 |
| fast harness w4, ReleaseSafe, minimal env | **0:15.64** | **1918** |

Notes:
- The `env -i` serial run and the w1 fast run land at the same wall time: with
  the env fix alone the harness is spawn-bound on git+zigit at ~1.4+1.8 ms.
- ReleaseSafe removes the DebugAllocator (start.zig uses c_allocator/smp path)
  and the Environ.Map cost; the remaining ~0.5 ms/run is fork/exec + real work.
- tmpfs vs disk was not separately measured: the write component is p50 20 ms
  under load but ~0 CPU, and object files are tiny; it is not the bottleneck.
  (Not measured: dedicated tmpfs run — see Limitations.)

## F4 — Prototypes (all in this clone only)

1. **`tests/fuzz_git_fast.py`** (from commit 507b24f4, reviewed): master
   process replays the exact serial rng/mutate stream, so input *i* is
   byte-identical to the serial harness at any worker count; each check still
   spawns a fresh git and a fresh zigit with the same argv/env/cwd/timeout;
   verdict logic copied verbatim; workers own private repo copies so object
   mutation stays exclusive. Verified: identical verdict counts at w1/w2/w4/w6.
2. **Minimal spawn env** (commit 9a2d50b5): the fast harness now spawns both
   binaries with a 13-key env (PATH, LANG, LC_ALL, TZ, HOME, GIT_*). cat-file
   on loose objects depends on none of the dropped variables; the oracle is
   unchanged. Same effect with zero code change: run the existing
   `tests/fuzz_git.py` under `env -i PATH=… HOME=… TMPDIR=…`.
3. **ReleaseSafe build for the fuzz stage** (`zig build -Doptimize=ReleaseSafe`):
   measurement only in this clone; gate defaults on main untouched.

## F5 — Oracle preservation and negative control

- Seeds/independence: same seed → same input stream; verdict counts identical
  across serial and all worker counts (27213/2787/0 at 10k).
- Crash/hang/timeout detection unchanged: every check still runs a real
  subprocess with `timeout=30`; zigit panics surface as nonzero rc +
  undocumented-error BUG.
- **Negative control** (raw/f5-negative-control.txt): injected a deliberate bug
  in `src/main.zig` (`cat-file -s` prints `size + 1`), rebuilt Debug, ran the
  fast harness (200 inputs, w1): `bugs=119`, exit 1, e.g.
  `00001-sha256-size-s.zobj: BUG: stdout differs git out:b'8\n' zigit out:b'9\n'`.
  Reverted the injection, rebuilt (sha 96a48d4b…), re-ran: `bugs=0`, exit 0.
  The faster harness still catches injected bugs; no counters were inflated.

## ETA for larger campaigns

Extrapolating the measured 1918 checks/s (fast w4, ReleaseSafe, minimal env,
this machine, single campaign; wall-clock, includes fixture build ~2 s):

| checks | ETA |
|---|---|
| 100k | ~52 s |
| 1M | ~8.7 min |
| 5M | ~43 min |
| 10M | ~1.45 h |

At the gate's current serial Debug full-env rate (53.1 checks/s idle) the same
10M checks would take ~52 h; at the gate's loaded rate (23.8/s) ~117 h.
No 10M campaign was launched (per instructions).

## Limitations / not measured

- The gate's 23.8 checks/s baseline was observed under load; my serial
  baseline (53.1 checks/s) was measured on the idle machine after the gate
  finished. The before/after comparison uses the idle serial run as "before".
- tmpfs vs disk not isolated (write cost is small and not the bottleneck).
- `unshare -n` run not performed: strace already shows zero network syscalls.
- ReleaseFast not benchmarked (machine constraint banned ReleaseFast build
  loops during the gate; ReleaseSafe already removes the dominant cost).
- `perf` was not used (load + restricted phase); attribution rests on
  getrusage CPU, strace -c/-f, and env-scaling microbenchmarks.
- CPU totals for pool-based runs understate grandchildren CPU; wall times are
  the reliable comparison and all runs used the same 30k checks.
- Scaling beyond w6 not measured (12 cores, but git oracle spawns also
  compete); w6 gave 306 checks/s on Debug.

## Scripts

- `tests/fuzz_git_fast.py` — parallel, oracle-preserving harness (prototype).
- `tests/fuzzperf_bench.py` — component attribution (spawn/mutate/write/compare).
- `tests/fuzzperf_startup.sh`, `tests/fuzzperf_envscale.sh`,
  `tests/fuzzperf_strace.sh`, `tests/fuzzperf_threads.sh` — startup/env/syscall
  diagnostics (validated in this run; results in raw/).
- Raw outputs: `docs/fuzzperf/raw/` (f0-*, f1-*, f2-*, f4-*, f5-*).

## Worker sweep (62 points, 31 configs x ascending + descending pass)

Raw table: `docs/fuzzperf/sweep.tsv` (wall, checks/s, cgroup peak RSS incl.
descendants, swap, OOM, load, CPU pressure; a point is flagged `noisy` if the
machine was not calm). All 62 points: status ok, no OOM, no swap, none noisy;
every run reported the same verdict counts as the serial harness. Machine: 12
cores, ReleaseSafe zigit, 10000 inputs (30000 checks) per point.

- Process workers saturate around 8-16 (~3400-3900 checks/s); going to 256
  gives no extra speed (peak 840 MB at 256, so memory is not the limit).
- Thread workers are slower and more variable (~2000 checks/s) but use far
  less memory (~190-210 MB at 256).
- Serial (1 worker) ~210-390 checks/s: the parallel harness is ~10x faster.
- Two passes differ by up to ~30% on the same point (e.g. process:stream:32
  3756 vs 2664): single-point ranking is within noise; read the plateau, not
  the maximum. This does not distinguish configs beyond "8-16 process workers".
- Timeouts of the git/zigit oracle are retried once, then counted as
  `TIMEOUT` (exit 2), never as a bug and never dropped.

Scripts: `tests/fuzz_git_fast.py` (executor process|thread, mode slices|stream),
`tests/fuzzperf_sweep.py`, `tests/fuzzperf_selftest.py` (synthetic bug detected
in 4 configs; the aggregator rejects repeated/missing ids), `tests/fuzz_ci_summary.py`.

## CI: 10M inputs

`.github/workflows/fuzz-10m.yml`: 100 shards x 100,000 inputs (seed = shard+1),
3 checks each, 4 process workers per runner, oracle = the runner's git
(`git --version` is saved per shard). Totals are re-derived from each shard's
summary line; the run fails on any bug, timeout, repeated seed or wrong total.
Not yet run on GitHub at the time of writing.
