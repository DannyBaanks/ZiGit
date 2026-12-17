# F6 packfiles

The branch is `swarm/f6-pack`, based on `633fbaa`. The sandbox marks
`.git` read-only. Commits live in the private copy `.zig-cache/git`
and the handoff is `.zig-cache/pack.bundle`. No changes to other clones.

## Storage

* `src/pack.zig` decodes v2/v3 PACK files, including commits, tags, trees,
  blobs, backward OFS_DELTA and REF_DELTA (including forward references).
  It checks the trailer, compressed stream boundaries, zlib checksums,
  declared and reconstructed lengths, base offsets and computed object IDs.
  An iterative resolver caches decoded bases and rejects stalled chains
  (cycles or absent bases). A single pack may contain at most 500,000
  entries with depth at most 128. The compressed input and the sum of
  inflated entry data plus delta results each have a 256 MiB limit.
  Lists grow as bytes arrive. These limits exclude allocator overhead,
  the index, hash maps and temporary copies.
* `src/delta.zig` reads Git copy/insert programs and encodes common prefixes
  and suffixes as copies. The window searches earlier same-type objects
  and keeps a smaller program when it saves space after base overhead.
  It does not try to reproduce Git's sort order or compression decisions.
* `src/pack_index.zig` reads and emits v1/v2 pack indexes with SHA-1 or
  SHA-256, including extended offsets, sorted names, fanout, v2 entry CRC32,
  the pack hash and the index hash. Reverse indexes are emitted in RIDX v1.
  The staging index is unchanged.
* `src/repo.zig` now owns a one-pack cache, falls back to `src/pack_store.zig`
  for missing loose objects and merges prefix matches by distinct ID.
  Existing refs, tree, commit and object APIs remain in use. `src/main.zig`
  adds command dispatch only.

## Commands

| Command | Implemented subset |
| --- | --- |
| `show-index` | stdin, `--object-format=sha1\|sha256` |
| `verify-pack` | multiple names, .idx/.pack or stem, `-v` / `--verbose`, `-s` / `--stat-only`, object format |
| `index-pack` | file or `--stdin`, `-o`, `--verify`, `--index-version=1\|2[,offset]`, `--[no-]rev-index`, object format, `--keep[=msg]`, `--promisor=msg` marker |
| `unpack-objects` | stdin, `-n`, `-q` |
| `pack-objects` | full IDs with optional paths on stdin, named files or `--stdout`, `--window=N`, `--depth=N`, `--delta-base-offset`, index version, quiet and progress summary |
| `count-objects` | plain, `-v` / `--verbose`, pack and loose totals, duplicate loose objects and common pack-directory garbage |

Named writes stage exclusive read-only `tmp_pack_*` files in the target
directory. Publication uses rename, with the index last. Hard links retain
old files during rollback. A named stdin pack uses no-replace rename.
The local `pack.writeReverseIndex` option defaults to true as observed
with Git 2.43.0. Unpacking validates the pack first and publishes each
loose object with the existing atomic object writer.

## Differential evidence and reproductions

`tests/cases.d/pack.sh` runs each case against system Git 2.43.0. The
negative control was built from `git archive 633fbaa` in `.zig-cache/before`.

```text
pass=0 fail=25 known=0
pass=25 fail=0 known=0
```

The first line is the baseline and the second is the branch. Run
`bash tests/diff.sh zig-out/bin/zigit '^pack\.'` for just these cases.

| Reproduction in an initialized repository | Result |
| --- | --- |
| Commit a file, run `git repack -ad`, then `zigit cat-file -p HEAD:f` | Reads packed history, including both delta encodings and hash formats. |
| Pack the blob from `printf 142`, prune it, then store `printf 784` loose and run `zigit rev-parse -q --verify 8324` | Ambiguous. A loose and packed copy of the same ID still resolves uniquely. |
| `git pack-objects --stdout <ids >p.pack`, then `zigit index-pack -o p.idx p.pack` | Compare .idx and .rev with Git using cmp. Cases cover v1, v2 and mixed 32/64-bit offsets, show-index, verbose verification and histogram output. |
| `zigit index-pack --stdin <p.pack` then `zigit count-objects -v` before and after `git prune-packed` | Counts duplicate loose objects and preserves the default reverse index. Also tested disabled reverse indexes, keep markers, promisor text and garbage. |
| In an empty repo run `zigit unpack-objects -n <p.pack`, then repeat with `-q` | Dry run leaves zero objects. Git reads every extracted ID after the real run. |
| `zigit pack-objects --stdout --window=0 <ids >plain.pack`, then repeat with `--depth=2` | Git indexes and verifies both. Named OFS packs also match regenerated Git indexes. |
| Append a byte to p.pack or flip the first CRC at byte 1052 of a one-blob SHA-1 v2 index and recompute its trailer | Verification fails even with a valid index hash in the CRC case. |
| `head -c 12 p.pack >short.pack`, then `zigit index-pack short.pack` | Reports early EOF and leaves no index. |
| `echo original >existing.pack`, then `zigit index-pack --stdin existing.pack <p.pack` | Rejects the existing destination and preserves the original bytes. |

An additional round trip packed `git rev-list --objects --all` from four
commits changing a 90 KB file and an annotated tag. With SHA-1 and SHA-256,
Git verified depth-three packs, pruned duplicates and passed `git fsck --strict`.
ZiGit then repacked the packed-only objects and reproduced `HEAD~2:f` byte for byte.

The Zig fuzzer now sends random delta programs and checksummed pack
mutations into the parsers. Unit tests cover invalid copies, zero opcodes,
bad offsets, oversized sizes, missing bases and excessive chain depth.
`python3 tests/fuzz_pack.py zig-out/bin/zigit 550` compares acceptance,
stdout and both index files for v2/v3 packs, recompressed delta mutations,
forward bases, cycles, truncation and checksum errors.

```text
sha1: accepted=111 rejected=439
sha256: accepted=112 rejected=438
```

## Limits and remaining differences

* Whole-pack verification trades random-access performance for checking
  all offsets, hashes and CRCs. A damaged entry invalidates the pack.
  A different valid pack or a loose object can satisfy the lookup, but
  dependent entries in a damaged pack cannot be salvaged. Git sometimes
  serves unaffected entries or even corrupt data. Index scanning is linear.
* Extended offset tables are exercised with forced offsets. Multi-gigabyte
  files exceed the input limit. Forcing every entry wide with
  `git index-pack --index-version=2,1 p.pack` creates an index that Git
  2.43.0 itself rejects on verification. ZiGit reads it. The mixed-width
  differential case uses a threshold of 12. Nonsequential extended table
  references are rejected. Reverse index contents are compared in tests
  but are not used or validated by the reader.
* `verify-pack -s` still validates the pack. Failure diagnostics, progress
  output and some option errors differ. No multi-pack index, alternates,
  partial-clone fetching, thin pack completion, strict connectivity checks,
  bitmap reuse or pack splitting. The branch has no F3 revision walker,
  so `--revs`, `--all` and preferred bases are unsupported.
* The writer is in-memory and its delta search is limited to common ends.
  Size and depth caps can reject otherwise valid Git packs. Pack-directory
  garbage reporting assumes the usual .git path. No exhaustive garbage
  accounting for loose fanout directories, linked worktrees or alternates.
* Publication is atomic per file. Failure rollback is best effort under
  concurrent writers, multiple simultaneous filesystem faults or process
  termination. No crash durability guarantee. A later failed loose write
  can leave earlier complete unpacked objects. The seccomp cases exercise
  fresh stdin publication with ENOSPC and EIO at each write and EIO at
  each rename, checking cleanup, retry and Git verification.

## Gates

Run with `ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-cache/global` and
`TMPDIR=$PWD/.zig-cache`. For faults set
`ZIGIT_FAULT_INJECTOR=$PWD/.zig-cache/deny.py` as in the F2 config report.
The pack cases use the bundled per-occurrence seccomp helper. The upstream
runner routes the six pack commands to ZiGit. The manifest gives each
skip a reason. Both cross-pack thin-pack scripts are entirely skipped.
The following summaries come from the final `zig build` runs with
`--summary all`.

```text
Build Summary: 3/3 steps succeeded; 22/22 tests passed
test success
pass=381 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
faults: pass=125 fail=0
Build Summary: 3/3 steps succeeded
faults success
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
t1300-config: 161 passed, 0 failed, 58 skipped
t1400-update-ref: 191 passed, 0 failed, 0 skipped
t1401-symbolic-ref: 25 passed, 0 failed, 0 skipped
t1402-check-ref-format: 99 passed, 0 failed, 0 skipped
t1403-show-ref: 20 passed, 0 failed, 0 skipped
t1503-rev-parse-verify: 12 passed, 0 failed, 1 skipped
t1600-index: 7 passed, 0 failed, 0 skipped
t2102-update-index-symlinks: 3 passed, 0 failed, 0 skipped
t2104-update-index-skip-worktree: 7 passed, 0 failed, 0 skipped
t2106-update-index-assume-unchanged: 2 passed, 0 failed, 0 skipped
t2107-update-index-basic: 10 passed, 0 failed, 0 skipped
t1003-read-tree-prefix: 3 passed, 0 failed, 0 skipped
t3006-ls-files-long: 3 passed, 0 failed, 0 skipped
t5300-pack-object: 25 passed, 0 failed, 23 skipped
t5302-pack-index: 21 passed, 0 failed, 14 skipped
t5303-pack-corruption-resilience: 4 passed, 0 failed, 32 skipped
t5313-pack-bounds-checks: 6 passed, 0 failed, 3 skipped
t5314-pack-cycle-detection: 0 passed, 0 failed, 2 skipped
t5316-pack-delta-depth: 0 passed, 0 failed, 5 skipped
t1050-large: 6 passed, 0 failed, 23 skipped
t5304-prune: 1 passed, 0 failed, 30 skipped
Build Summary: 3/3 steps succeeded
upstream success
```

Upstream overall had 683 passed, 0 failed, 407 skipped.
The added scripts had 63 passed, 0 failed, 132 skipped.
