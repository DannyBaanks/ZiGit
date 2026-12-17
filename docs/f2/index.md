# F2 staging index

Git 2.43.0 on Linux, Zig 0.16.0. The unit, differential and upstream gates passed. The full fault gate is still blocked by the sandbox's denial of ptrace. Both index fault cases passed independently.

## Coverage

- [src/index.zig](../../src/index.zig) reads and writes DIRC v2–4. It handles network-order stat fields, raw repository-sized OIDs, bytewise path and stage ordering, assume-valid, skip-worktree, intent-to-add, capped name lengths, v2/v3 alignment and v4 biased prefix deltas. Git selects v2 for a requested v3 without extended bits and promotes v2 to v3 when they appear. V4 stays compressed. The trailer covers the whole preceding file with SHA-1 or SHA-256. An all-zero trailer denotes an omitted hash. The reader accepts that convention and the writer always computes the digest.
- The library reads and writes recursive TREE records, invalidates changed ancestors and retains siblings. Unknown uppercase extensions are skipped and required extensions are rejected. A writer acquires an exclusive sibling lock before reading, writes the snapshot there and renames it. Errors unwind the lock. GIT_INDEX_FILE selects the target. As in Git, a failed update can leave a complete loose blob.
- [src/cmd_index.zig](../../src/cmd_index.zig) implements the commands below. Configuration comes from the existing local Config.get interface. Worktree stat data uses Linux statx with no final symlink traversal. Symlink blobs contain the link text. The CLI uses the existing loose object store and tree serializer. Git runs only in tests.

| Command | Implemented |
| --- | --- |
| update-index | --add, --remove, --force-remove, --replace, both --cacheinfo forms, --stdin, --index-info with all three record layouts, -z, --chmod=+x/-x, --[no-]assume-unchanged, --[no-]skip-worktree, --index-version, --show-index-version, --info-only, --verbose, basic --refresh and --really-refresh with -q and --ignore-missing. Honors GIT_INDEX_VERSION and index.version on creation, core.filemode and core.symlinks. |
| ls-files | -c/--cached, -s/--stage, -u/--unmerged, -d/--deleted, -m/--modified, simple -o/--others, -t, -v, -z, --debug, --full-name. Literal paths and directory prefixes, relative names and core.quotePath. |
| write-tree | Recursive trees, --missing-ok, --prefix=, refusal of unmerged entries and missing blobs, gitlinks, omission of intent-to-add entries. Valid root tree reuse and cache regeneration. |
| read-tree | --empty, replacement or --prefix= insertion with overlap checks. Full OIDs and unique loose prefixes, including peeling commits and annotated tags. Only the index changes. |

## Verification

All test scratch space and the Zig global cache were redirected under the clone's .zig-cache. For the unit gate the summary flag makes the otherwise silent result visible.

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 18/18 tests passed
test success
+- run test 18 pass (18 total) 1s MaxRSS:6M
   +- compile test Debug native success 564ms MaxRSS:148M
```

The dispatch-only change to main leaves its test imports alone. Run the index codec test separately with `zig test src/index.zig`.

```text
All 7 tests passed.
```

`zig build diff`

```text
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=198 fail=0 known=4
```

The four known differences are the existing loose object corruption cases. [tests/cases.d/index.sh](../../tests/cases.d/index.sh) adds 70 passing cases. The groups cover stat fields and modes, format precedence, long v4 names, flags, stages, stdin, cacheinfo and removals, alternate indexes, quoted names, worktree comparisons, path and lock errors, extensions, bad checksums, cache invalidation, missing objects, prefixes and tree round trips. Git produces existing v4 and intent-to-add indexes for ZiGit. Git reads ZiGit's output with ls-files, write-tree and status. Byte comparisons of stat fields and TREE use a second Git index in the same sandbox so inodes and timestamps agree.

Negative control built from `git archive 2e6d949` in .zig-cache/before, using `bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^index\.'` with the new cases.

```text
pass=0 fail=70 known=0
```

`zig build faults`

```text
faults: pass=17 fail=12
  hash-object/link-eio
  hash-object/link-exdev
  hash-object/link-eperm
  hash-object/tmpfile-unsupported
  mktree/link-eio
  mktree/link-exdev
  mktree/link-eperm
  mktree/tmpfile-unsupported
  commit-tree/link-eio
  commit-tree/link-exdev
  commit-tree/link-eperm
  commit-tree/tmpfile-unsupported
Build Summary: 1/3 steps succeeded (1 failed)
```

The unmodified 2e6d949 fault suite and binary reported `faults: pass=15 fail=12` with the identical failure list. The sandbox rejected PTRACE_TRACEME before strace could start the program. This also prevented the temporary-file probe from obtaining a syscall number. The original failure-expected cases can count a tracer failure as success, so this run cannot certify the old fault checks. The request to run outside the sandbox was rejected. Re-run the gate with ptrace available.

The two additions to [tests/faults.sh](../../tests/faults.sh) run without ptrace. A zero file-size limit with SIGXFSZ ignored makes a cacheinfo write fail. A directory at GIT_INDEX_FILE makes read-tree's rename fail. Both check exit 128, destination integrity, lock cleanup and a successful retry verified by Git. Running just these cases gave the following results.

| Binary | Summary |
| --- | --- |
| Git 2.43.0 | `faults: pass=2 fail=0` |
| ZiGit 2e6d949 | `faults: pass=0 fail=2` |
| ZiGit F2 index | `faults: pass=2 fail=0` |

`zig build upstream`

```text
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
t1600-index: 7 passed, 0 failed, 0 skipped
t2102-update-index-symlinks: 3 passed, 0 failed, 0 skipped
t2104-update-index-skip-worktree: 7 passed, 0 failed, 0 skipped
t2106-update-index-assume-unchanged: 2 passed, 0 failed, 0 skipped
t2107-update-index-basic: 10 passed, 0 failed, 0 skipped
t1003-read-tree-prefix: 3 passed, 0 failed, 0 skipped
t3006-ls-files-long: 3 passed, 0 failed, 0 skipped
```

All scripts combined gave 112 passed, 0 failed, 216 skipped. The new scripts gave 35 passed, 0 failed, 0 skipped. No skip entries changed. The existing F1 totals include their original skips. Counts include upstream setup and cleanup. The wrapper sends the four index commands to ZiGit alongside F1 commands. Git handles porcelain, including setup and verification. In particular t1600 creates indexes with Git add and checks their versions through ZiGit.

- t1003 exercises prefix binding with a raw tree OID. It covers all four commands.
- t1600 and t2104 cross-check version selection and extended flags.
- t2102 and t2106 check symlink emulation and the effect of assume-unchanged on Git checkout.
- t2107 tests arguments, atomic failure, chmod and version changes.
- t3006 stresses the length cap and near-identical very long paths.

These scripts can run in full with the wrapper. The setup and cleanup of t0090 depend on HEAD resolution, t2101 needs --again and t3000 uses directory grouping and excludes. The differential cases directly exercise cache preservation, updates and basic untracked listing without those dependencies.

## Differences found and corrected

The 2e6d949 binary rejects all four commands. In addition to that control, the following cases failed on intermediate builds before the fixes. Run each in a fresh `git init -q` repository with G set to Git or the absolute ZiGit binary. For examples using an OID, set `o=$(echo x | git hash-object -w --stdin)`. For the prefix example use `touch f && git add f && t=$(git write-tree)`.

| Minimal reproduction | Correction |
| --- | --- |
| `touch f && GIT_INDEX_VERSION=xxx $G update-index --add f` | Warn with “Using version 3” even though this entry serializes as v2. |
| `echo x >f && touch .git/index.lock && $G update-index --add f` | Finish hashing the blob before reporting contention. Preserve the other writer's lock. |
| `$G update-index --add --cacheinfo 100644,$o,git~1/config` | Reject the short alias. |
| `$G update-index --add --cacheinfo 100644,$o,sub/.GIT./x` | Reject dot or space suffixed aliases in subdirectories. |
| `$G read-tree --prefix=/dir/ "$t"` | Diagnose the absolute prefix before walking the tree. |
| `touch a && git add a && git update-index --assume-unchanged a && rm a && $G ls-files -dmt && $G update-index --remove a` | A missing path counts as deleted and modified and can still be removed. |
| `mkdir sub && touch a && git add a && cd sub && $G ls-files ../a` | Print ../a relative to the caller. |
| `git config core.symlinks false && git update-index --add --cacheinfo 120000,$o,f && echo new >f && $G update-index f` | Preserve the symlink mode of an emulated link. |
| `mkfifo pipe && timeout 2 "$G" update-index --add pipe` | Reject unsupported types before reading so the FIFO cannot block staging. |

## Open differences and limits

- Git ls-files often accepts a flipped checksum byte. ZiGit explicitly verifies the trailer per the task. The checksum test uses Git fsck for the diagnostic after flipping the last byte of a committed index.
- No refs, merges, multi-tree overlays, checkout, split/sparse index, pack lookup or submodule HEAD resolution. These need other phases. Gitlinks can be supplied by OID. Optional extensions other than TREE are dropped on rewrite, including resolve-undo metadata. The writer does not implement index.skipHash.
- Worktree handling targets Linux. No attribute filters, CRLF conversion, full stat-cache optimizations or submodule refresh. The current modified check reads file contents. The command arena holds the index and object data in memory. Cache regeneration can visit unchanged siblings.
- No general pathspec language, ignore/exclude traversal, nested-repository grouping, --directory, --again or exhaustive option/diagnostic parity. Path protection covers common .git aliases, with no complete HFS/NTFS configuration emulation. Prefix file/directory overlap is rejected conservatively. In Git 2.43 a path such as dir/file can sometimes coexist with dir/file/child after a prefix read and cause write-tree to fail later.
