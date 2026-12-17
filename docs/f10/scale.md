# F10 scale

Tested on x86_64 Linux with Zig 0.16.0 and Git 2.43.0. No new commands or flags.

## Storage and transfer

* Ordinary packed reads use the v1/v2 index and an 8 KiB positional reader. They follow OFS distances or look up REF base IDs in that pack, then inflate and apply the chain from the base out. The requested object still has to hash to its ID. Ordinary lookup skips the archive digest and entry CRCs. The existing index checksum and ordering checks remain.
* The repository owns a 256-slot direct-mapped cache of reconstructed bases. It releases collisions, clears on pack changes or byte pressure, and honors the local `core.deltaBaseCacheLimit` in bytes with K/M/G suffixes (default 96 MiB, zero disables payload retention). Each active operation has bounded I/O windows instead of mapping a pack. There is no tunable mmap pool or parsing of `core.packedGitLimit`.
* `index-pack`, `unpack-objects`, `verify-pack`, incoming packs and maintenance use a shared scanner. It hashes plain objects in chunks, records entry boundaries, checks the trailer and computes CRCs in a second sequential pass. Index verification compares offsets, IDs, pack hash and available CRCs. Forward REF deltas resolve in dependency order. The scanner rejects missing bases, excessive depth, duplicate IDs and trailing data. Maintenance retains its integrity check before destructive operations.
* Input pipes go to exclusive temporary files unlinked immediately after opening. Named pack creation, gc and repack also use a seekable spool. Pack, reverse index and index publication still stages files and publishes the index last, with rollback. Receive checks connectivity before publication. Unpack verifies the pack first and publishes individual loose files atomically. There is no all-or-nothing transaction across loose objects.
* `pack-objects --stdout`, upload-pack and push emit hashed zlib streams. Sideband framing and download use bounded buffers. The encoder keeps at most the requested window and 16 MiB of candidates. Blobs over `core.bigFileThreshold` (default 512 MiB) are ineligible for deltas. Plain blobs above the smaller of that value and the candidate capacity use incremental hashing and recompression on transfer and unpack. The local config reader uses Config.get and config.integer. There are no aggregate pack-byte or transport-session ceilings.
* Peak payload storage depends on active objects, the cache and compression buffers. Deltas still require a materialized base, instructions and result. The ordinary readObject API returns a full object. Index rows, verification metadata, ID lists, graph state, control packets and the pack-objects input list can grow with object or ref count. Temporary disk use grows with compressed pack size. The 128-deep chain guard remains. Delta output is limited to u32 size. No thin-pack repair or external REF bases. The writer uses the existing common-prefix/suffix delta encoder. It produces larger packs than Git on zls.

## Integration

Checkout checks leading components before creating the gitlink directory and leaves existing directories intact. A missing submodule repository keeps the index ID. For existing tracked links with a nested repository, status and diff compare HEAD and add stages the changed ID. Porcelain v2 distinguishes S... and SC... records. The tree reader, ls-files, tree writer, commit, diff formatter, fsck and transport already understood mode 160000. Graph traversal skips those edges. The plumbing worker owns ls-tree. Tests use Git ls-tree to inspect a resulting commit. There is no submodule command, automatic initialization, recursive dirtiness analysis, or support for merging conflicting submodule histories.

Shared edits include the pack command and codecs, repository cache and config, checkout, transport graph and endpoints, maintenance inventory/repack/fsck, the selfhost index reader, and narrow changes in cmd_diff, cmd_worktree, status and cmd_log. The loose header reader and object path helper are public for streaming. The log default uses packed fanout counts. Explicit --abbrev still wins.

## Reproductions and controls

Build the negative control and run the focused cases from the checkout.

```sh
mkdir -p .zig-cache/before
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" TMPDIR="$PWD/.zig-cache"
git archive f5feae6 | tar -x -C .zig-cache/before
(cd .zig-cache/before && zig build -Doptimize=ReleaseFast)
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^scale[.]'
zig build -Doptimize=ReleaseFast
bash tests/diff.sh zig-out/bin/zigit '^scale[.]'
zig build selfhost -Doptimize=ReleaseFast -- ../zls ../ISyCode ../ISyCoLang ../ISyMCP
```

All six tests are in tests/cases.d/scale.sh. Each was checked on BASE.

| Case | Minimal trigger | BASE result |
|---|---|---|
| scale.gitlink | Commit an absent 160000 ID and read-tree --reset -u HEAD | UnsupportedGitlink |
| scale.gitlink-update | Initialize the tracked directory at a different HEAD and run status, diff and add | Missed the changed revision |
| scale.unrelated-corruption | Damage the first of two plain packed blobs and cat-file the second | Valid object rejected |
| scale.log-width | Pack 17,000 blobs and log -1 --oneline | Seven digits where Git uses eight |
| scale.big-file | Set the threshold to 1k and pack three similar 4 KiB blobs | One plain object instead of three |
| scale.big-packed | Repeat with 128 KiB packed inputs, unpack in a fresh store and hash the results | One plain object instead of three |

The BASE binary failed both full single-branch, no-tag bare source clones with `fatal: upload-pack: MissingObject` and `fatal: clone: EndOfStream`. Use `git clone --bare --no-local --single-branch --no-tags ../zls .zig-cache/zls.git` followed by the BASE binary's `clone .zig-cache/zls.git .zig-cache/base-zls`, and repeat for ISyCode. The zls branch has 20,970 reachable objects totaling 393,337,630 bytes.

## zls benchmark

One paired observation, Git first. ReleaseFast, no cache flush or CPU isolation, concurrent workers. Bash EPOCHREALTIME surrounds /usr/bin/time -v as in tests/bench.sh. RSS is maximum reported KiB, not a sum of client and server. Both tools cloned the same local bare source, then ran log -n 1000, status --porcelain=v2, checkout -q of the oldest first-parent commit, an untimed Git checkout of the original tip, gc and fsck --full --strict. Git verified the tips and resulting stores. Git can hard-link the source and retains extra unreachable tags. ZiGit walks the graph and recompresses reachable objects.

| Operation | Git ms | ZiGit ms | Git KiB | ZiGit KiB |
|---|---:|---:|---:|---:|
| clone | 22.036 | 22356.962 | 8844 | 30656 |
| log | 9.934 | 28.144 | 6084 | 5524 |
| status | 19.735 | 110.669 | 8700 | 4820 |
| checkout | 22.753 | 16.676 | 9552 | 5080 |
| gc | 144.117 | 16982.146 | 21176 | 55580 |
| fsck | 1004.467 | 7351.471 | 119200 | 18356 |

Clone and fsck were below four times Git's RSS in this sample. Status matched. One default log line differed in a conflict comment before commit 0b33d4b4 in the output. Git expands a tab after # to seven spaces, while ZiGit retains the tab. This formatting issue remains open. The selfhost checks separately compare full IDs, parent lists, trees, subjects and oneline output.

## Large-file and fault checks

A 513 MiB zero-filled blob was stored by Git with `head -c 537919488 /dev/zero | git hash-object -w --stdin >id`. ZiGit ran `pack-objects --stdout <id >big.pack`. Git index-pack and verify-pack reported one non-delta object of 537919488 bytes. ZiGit verify-pack and unpack-objects into a fresh repository succeeded. Git cat-file -s returned 537919488 and Git fsck --strict with the ID as root succeeded. GNU time reported 2.78 s and 2268 KiB to pack, 0.86 s and 2100 KiB to verify, 3.83 s and 2268 KiB to unpack. This is a compressible input. These measurements cover the large plain-blob path, not the general readObject API or an enormous delta base.

The first upstream run found a stack regression in t6120.72, t6120.73 and t7004.199. Running `ulimit -s 128` in a subshell and then `zigit name-rev HEAD~10` in the packed zls source reproduced a fault in inflate. The cache now owns a reusable heap window. The same command, describe --tags --always HEAD~10 and tag --contains HEAD succeeded under that limit.

tests/faults.sh now probes both index-pack --stdin and named pack-objects, including writes to the unlinked spool. It derives syscall occurrence numbers per process and checks cleanup and retry with Git verification. Ptrace was denied. Fault runs used the existing seccomp helper. The coordinator's strace path was not executed here.

## Full-branch selfhost

The selfhost harness uses a single-branch, no-tag Git source copy and checks resulting stores and output with Git after each step. The checkout itself still points at BASE because the worker commits are in a private GIT_DIR. Both full runs passed. The second run included the streaming large-blob change at abdbbe6. The subsequent change at 2ed9077 moved the random-read inflater window to heap storage for the restricted-stack tests. The zls timing sample above was taken at 854372b.

```text
PASS ZiGit f5feae69499f187b865f94e73df5647279c619ad
PASS stress 72ee295690e0ab96ecad4e316d6ddacae163490d
PASS zls 99c601f7a62483a131ae59ef8b92663a57cca020
PASS ISyCode 9c5aabddf4190be6e0e0a776dd0302049ea613a3
PASS ISyCoLang 193aca5bcbe536aaa686c2d375de9945936d556c
PASS ISyMCP eb7475e80e8aee864d6f8cbdaf9c378ce10fd501
```

## Final gates and handoff

No upstream routes or skips changed. Totals include fixture commands and tests run by Git under the existing wrappers. In particular, t5314 and t5316 remain entirely skipped. The scanner's cycle and depth guards are covered separately by Zig tests.

```text
92 scripts: 3433 passed, 0 failed, 2043 skipped

zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
+- run test 23 pass (23 total) 1s MaxRSS:6M
   +- compile test Debug native success 482ms MaxRSS:160M

zig build diff -Doptimize=ReleaseFast --summary all
pass=905 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
+- run bash success 4m
   +- compile exe zigit ReleaseFast native success 53s MaxRSS:1G

ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all
faults: pass=271 fail=0
Build Summary: 3/3 steps succeeded
faults success
+- run bash success 38s
   +- compile exe zigit Debug native cached 8ms MaxRSS:38M

zig build upstream --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
+- run bash success 6m
   +- compile exe zigit Debug native cached 12ms MaxRSS:38M

```

The sandbox makes .git read-only. Commits are on swarm/f10-scale under GIT_DIR=.zig-cache/git. The handoff is .zig-cache/scale.bundle. Nothing was pushed. The selfhost harness removed its working stores. Sandbox approval failed for cleanup of the standalone source copies and benchmark fixtures under .zig-cache. They are excluded from the bundle.
