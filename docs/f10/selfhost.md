# F10 self-hosting and performance

ZiGit can clone and maintain its own history through this workflow. This tests local SHA-1 repositories on x86_64 Linux with Zig 0.16.0 and Git 2.43.0. It makes no general parity claim. There are no new CLI commands or options.

## Reproduction

Run from the checkout root. Both build steps are opt-in. The default selfhost inputs are the checkout and a generated repository. Additional arguments select local sources, optionally at historical tips.

```sh
mkdir -p .zig-cache/before
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" TMPDIR="$PWD/.zig-cache"
git archive d758ff3 | tar -x -C .zig-cache/before
(cd .zig-cache/before && zig build -Doptimize=ReleaseFast)
bash tests/bench.sh .zig-cache/before/zig-out/bin/zigit before
zig build bench -Doptimize=ReleaseFast -- after
zig build selfhost -Doptimize=ReleaseFast -- ../ISyCoLang ../ISyMCP \
  ../zls@cf9b49a67b15693d62926ea11d17f53efc60be50 \
  ../ISyCode@c9bb088533694959dc2d5924612fc4a217c610bd
```

The checkout goes straight to ZiGit's local clone. Additional repositories go through a private bare Git clone of HEAD's branch without tags or a fetch of the specified ancestor and all its parents. No writes go to the sources. The shared fixture in `tests/bench-fixture.sh` uses Git fast-import, 2,000 numbered text files, 16 directory levels, renames, changing binary data and five merges. Git repacks with depth and window 50. verify-pack found a tree delta at depth 49. The local ZiGit transport generates its own pack, so the depth measurement describes the source.

`tests/selfhost.sh` checks clone, history, root checkout, return to the branch, side branch, untracked file, staged file, commit, two-parent merge, gc, repack -ad and fsck --full --strict. It checks the tip against the source, both merge parents and merged content. Each phase creates a fresh copy for Git with optional locks disabled. Git runs fsck --full --strict. Both tools must agree byte for byte on log --format=%H%n%T%n%P, status --porcelain=v2, all ref names and rev-parse of HEAD and each ref. History also compares subject and oneline formats and diff --no-renames --name-status from the first-parent root. Git reads the resulting state. This does not prove Git would have generated identical commit messages, reflogs or pack bytes.

| Passing input | Tip | Reachable commits |
|---|---|---:|
| ZiGit BASE | d758ff3 | 141 |
| ZiGit private branch before report | 203c7ee | 146 |
| stress | 72ee295 | 1106 |
| ISyCoLang | 193aca5 | 166 |
| ISyMCP | eb7475e | 664 |
| zls historical | cf9b49a | 2640 |
| ISyCode historical | c9bb088 | 427 |

The private branch was tested separately through a bare copy. To reproduce the larger failures, pass `../zls` or `../ISyCode` without the revision. Full branch clones on BASE and the patched binary gave `upload-pack: MissingObject` then `clone: EndOfStream` (128) at zls 99c601f (3793 commits) and ISyCode 9c5aabd (1255 commits). Summing reachable object sizes via Git cat-file gave 393337630 and 558940728 bytes respectively. Both exceed the 256 MiB decode and encode budgets. Failed pack reads can surface as missing objects. Streaming and splitting large transfers remain open. The zls tip 3c97eba also gave `UnsupportedGitlink` on BASE. Submodule checkout remains outside this work.

## Benchmarks and controls

[BASE samples](bench/before.tsv) and [patched samples](bench/after.tsv) contain three runs per tool per command, Git first. Set BENCH_RUNS to change the count. The table shows median milliseconds and median peak RSS in KiB. Wall time uses Bash EPOCHREALTIME around /usr/bin/time -v including launch overhead because GNU time rounds very short runs to zero. Both its elapsed field and max RSS are in the TSV. No cache flushes or CPU isolation. Other tests and workers ran concurrently. Git can hard-link a local clone. ZiGit invokes its own upload-pack. RSS is the reported maximum, not a sum of concurrent processes.

| Operation | Git ms | BASE ms | Patched ms | Git KiB | BASE KiB | Patched KiB |
|---|---:|---:|---:|---:|---:|---:|
| clean | 5.038 | 70.156 | 68.771 | 5648 | 31924 | 32896 |
| log | 6.382 | 68.373 | 57.933 | 5284 | 31928 | 31936 |
| short | 6.446 | 1005.319 | 65.852 | 5168 | 31748 | 31936 |
| count | 5.427 | 59.051 | 56.867 | 5328 | 30960 | 31680 |
| diff | 9.539 | 2187.173 | 87.264 | 7560 | 32668 | 33024 |
| delta | 2.297 | 54.029 | 57.19 | 4828 | 30556 | 31040 |
| fsck | 71.725 | 214.058 | 210.361 | 10284 | 100684 | 101632 |
| checkout | 41.128 | 206.28 | 206.226 | 7812 | 34628 | 35456 |
| dirty | 14.092 | 71.369 | 70.116 | 6504 | 33000 | 33920 |
| add | 202.934 | 2026.47 | 205.249 | 6168 | 4544 | 5248 |
| fetch | 11.373 | 335.037 | 337.246 | 5496 | 76756 | 77636 |
| clone | 52.034 | 1361.617 | 834.445 | 5620 | 81864 | 82884 |
| gc | 56.783 | 1344.243 | 954.652 | 11384 | 217056 | 218184 |
| repack | 35.677 | 1224.431 | 871.93 | 11432 | 166696 | 167744 |

Git columns use the patched run's Git samples. Clean and dirty are porcelain v2 status. Log and short request 1,000 entries in default and oneline formats. Count runs rev-list --all --count. Diff compares the root to the tip without rename detection. Delta reads the deepest tree with cat-file. Checkout moves from tip to root. Add stages all 2,000 edited files. Fetch brings in one new commit. GC and repack -ad each start from their own fresh copy. The runner compares read outputs and staged tree IDs, checks checkout and transport tips, and checks integrity after clone and maintenance.

* `src/pack_store.zig`, `src/selfhost_index.zig` and `src/repo.zig` retain a single validated index separately from the existing decoded pack cache. Each directory scan checks the name, inode, size, mtime and ctime. A binary lower bound on sorted rows narrows full IDs and odd or even hex prefixes. Duplicate and ambiguity checks still cover other packs and loose objects. Reproduce with `log -n 1000 --oneline`, root-to-tip diff or `add files` in the fixture. BASE reparsed and scanned the index on every abbreviation or missing object. The new differential case `selfhost.packed-prefix` packs blobs containing 142 and 784 together and checks adjacent five-digit prefixes and their ambiguous four-digit prefix. The timing samples are the negative control for speed.
* `src/pack_write.zig` uses a per-object 64 KiB stack buffer with page fallback for candidate deltas and compression. BASE used the page allocator even for tiny temporary candidates. Run clone, gc or repack -ad on the same fixture for the combined before/after comparison. The experiment does not isolate the effect of each change.
* Peak RSS increased on several commands. Replacement of the single cached index can still thrash across packs. Single-object reads still decode and verify the entire pack. Incremental fetch, checkout and maintenance memory remain expensive. No new stat shortcuts, relaxed integrity checks or increased pack limits.

## Cross-compilation

Each `zig build -Dtarget=<target> --summary all` finished with `Build Summary: 3/3 steps succeeded` for aarch64-linux, x86_64-macos, aarch64-macos and x86_64-windows. Only native x86_64 Linux was executed. No runtime claims for cross builds.

BASE failed `zig build -Dtarget=x86_64-windows` with three errors involving comptime cwd and Permissions.fromMode. Further errors exposed Linux statx taking a Windows handle and a missing Zig Windows readonly constant.

* `cmd_init`, `cmd_config`, `cmd_commit` and `merge_store` call the cwd function at runtime.
* `repo` and `pack_write` share read-only permissions. `cmd_checkout` uses std file defaults and `cmd_diff` guards executable-bit access.
* `cmd_index` uses no-follow File.Stat outside Linux, leaving device, uid, gid and ctime zero. `cmd_pack` uses logical file size there instead of allocated blocks. `commit_ident` guards Linux UID and hostname calls. Implicit identity, path handling, symlinks and metadata parity remain untested off Linux.

## Gates and delivery

No upstream routes or skips changed. Counts include fixture setup and commands handled by built Git under the existing wrappers. Summing the script counters gave the following result.

```text
92 scripts: 3433 passed, 0 failed, 2043 skipped
```

Ptrace was denied. Faults used the existing seccomp injector. The initial Debug diff run before adding the packed-prefix case printed `pass=895 fail=3 known=4`. The sandbox blocks a DNS socket during implicit identity resolution, and Zig Debug prints an unexpected errno stack trace to stderr. The approval request to rerun outside the sandbox failed. The archived BASE Debug binary reproduced the same failures with the filter below. ReleaseFast ran the complete suite with identical comparisons and no Debug tracing.

```text
^f3.commit.(missing-ident|implicit-committer|implicit-author)$
pass=0 fail=3 known=0
failed: f3.commit.missing-ident f3.commit.implicit-committer f3.commit.implicit-author
```

```text
zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
+- run test 23 pass (23 total) 1s MaxRSS:6M
   +- compile test Debug native success 438ms MaxRSS:157M

zig build diff -Doptimize=ReleaseFast --summary all
pass=899 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
+- run bash success 55s
   +- compile exe zigit ReleaseFast native cached 8ms MaxRSS:38M

ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all
faults: pass=250 fail=0
Build Summary: 3/3 steps succeeded
faults success
+- run bash success 24s
   +- compile exe zigit Debug native cached 9ms MaxRSS:38M

zig build upstream --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
+- run bash success 3m
   +- compile exe zigit Debug native cached 9ms MaxRSS:37M

```

The sandbox mounts .git read-only. Commits use GIT_DIR=.zig-cache/git with a local worker identity on swarm/f10-selfhost. The handoff is .zig-cache/selfhost.bundle. Nothing was pushed.
