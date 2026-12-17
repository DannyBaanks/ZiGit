# F5 merge and replay

Built with Zig 0.16.0 in the private copy of the Git directory on
`swarm/f5-merge`, starting at `8dbf06a`. The sandbox mounts the clone's
Git metadata read-only. Delivery uses `.zig-cache/merge.bundle`. The
ordinary checkout still points at the baseline. No transport commands,
C backend, external diff tools or new dependencies are involved.

## Scope

| Command | Implemented and exercised |
| --- | --- |
| merge-base | Two tips, a tip against the union of other histories, -a/--all, --octopus, --independent, --is-ancestor and --fork-point including the default HEAD. Reachability follows child-before-parent order even with clock skew. Dates order the best bases, with reverse discovery order for ties. |
| merge-file | File replacement or -p/--stdout, -q/--quiet, up to three -L labels, --ours, --theirs, --union, --diff3, --zdiff3, --no-diff3, --marker-size, local merge.conflictStyle and --object-id. Conflicts count up to exit 127. Binary input returns 255. |
| read-tree | -m with three trees, -u, -i, -n/--dry-run and basic --aggressive. Preserves nontrivial stage 1/2/3 entries including the normal non-aggressive delete cases. Existing ls-files -u/-s reads these. Diff can show combined text patches, cached unmerged paths, names, status, raw and basic statistics. |
| merge | Two independent heads including fast-forward, --ff, --ff-only, --no-ff, --no-commit, --squash, -m, --no-edit, --log, --stat, -q, --abort, --continue, simple branch mergeoptions, merge.ff, redundant tips and initial pull. Clean and conflicted text merges, add/add and modify/delete, one-sided rename with edits. Writes ORIG_HEAD, pending merge files, AUTO_MERGE and squash messages as applicable. Multiple best bases cause an explicit refusal before updating the worktree. |
| cherry-pick and revert | Individual commits, explicit lists and common range forms. Supports -n, -m parent, cherry-pick -x, signoff, --allow-empty, --keep-redundant-commits, --continue, --abort and --skip. Multi-step progress uses sequencer/head, abort-safety, todo and options. A stopped operation uses CHERRY_PICK_HEAD or REVERT_HEAD when applicable. |
| rebase | Non-interactive merge backend, explicit upstream, --onto, --merge, -q, --continue, --skip and --abort. Detaches HEAD for replay, preserves authors, updates the original branch at finish, and records ORIG_HEAD, reflog actions, rebase-merge progress and conflict state. |

The text engine in `src/merge_file.zig` aligns each side to the ancestor
using F4 edit scripts. It groups overlapping edits, refines conflicts
against the two sides and combines nearby conflict regions. Diff3 keeps
the ancestor region. Zdiff3 moves common edges outside the markers.
`src/merge.zig` uses F4 rename detection and histogram comparisons, F2
tree unpacking and writing, F3 commit building, identity resolution and
revision walking, and the existing ref transaction implementation.

## Shared files

* `src/main.zig` only adds command dispatch.
* `src/cmd_checkout.zig` exports tree, same, unionPaths, materialize and
  refresh. The worktree writer stages through the existing checkout code.
* `src/cmd_index.zig` accepts dry runs of plain read-tree, including the
  setup operation in t1000. The index codec and ls-files are unchanged.
* `src/cmd_diff.zig` delegates a path's stages once to `merge_diff.zig`
  and avoids reporting a second deletion in the tree comparison.
* `src/cmd_refs.zig` exports indexRevision for merge-file --object-id.
  `src/cmd_commit.zig` exports signoff. Object, config, refs, commit,
  pack and diff engine implementations are unchanged.

## Differential evidence

The merge cases are confined to `tests/cases.d/merge.sh`. All use exact
mode. Git builds the fixture histories. The checks include commit bytes,
parents, messages, selected reflog entries, worktree contents, index stages
and state file contents in addition to the harness snapshot. Git 2.43.0 is
the oracle. To reproduce the negative control from the clone root, use the
following commands with an empty baseline build directory.

```sh
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" TMPDIR="$PWD/.zig-cache/tmp"
mkdir -p "$TMPDIR" .zig-cache/before
git archive 8dbf06a | tar -x -C .zig-cache/before
(cd .zig-cache/before && zig build)
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^merge\.'
bash tests/diff.sh zig-out/bin/zigit '^merge\.'
```

### Corrections found by comparison

Each named case is reproducible by substituting its name in the filter.
The merge_history fixture commits root, then changes f differently on
master and side. The merge_clean fixture changes g on master instead.

| Case | Minimal reproduction and correction |
| --- | --- |
| merge.crisscross | Give two merges reversed parent lists and equal timestamps. Compare merge-base --all in both directions. Equal-date bases needed reverse discovery order. |
| merge.file-objects | Stage three blobs and run merge-file --object-id :ours :base :theirs. Use the index resolver and recognize the implicit empty blob. |
| merge.file-cap, merge.file-ztrim, merge.file-crlf | Repeat separated conflicts past the cap, trim shared lines around a zdiff3 conflict and render CRLF markers on CRLF inputs. |
| merge.read-retry, merge.read-dry | Reject -u without -m, then retry -mu root master side. No stale lock or modified index after validation. Plain read-tree -n was missing in t1000 setup. |
| merge.combined, merge.raw | After a conflicting merge, compare diff, diff-files and diff --cached --raw. Unmerged entries previously aborted the comparison. The working form can emit both U and M for one path. |
| merge.ff-only-orig, merge.ff-dirty, merge.ff-staged, merge.ff-untracked | Diverge and try --ff-only, or change a path before fast-forwarding. Preserve ORIG_HEAD on refusal, show advice, protect obstructing files and carry unrelated staged edits. |
| merge.squash-conflict | Run merge --squash side on divergent edits. Keep the commit list in SQUASH_MSG and conflict comments in MERGE_MSG. |
| merge.rename, t6402.46 | Rename f on one side and edit it on the other. Pair the source and target before merging. An empty source needs to stay unpaired. |
| merge.log, merge.config, merge.unborn | Compare merge --log side, branch.master.mergeoptions=--no-commit and merge --ff-only from an empty orphan. Use the short branch label, respect options and log the initial pull. |
| merge.pick-root, merge.pick-multi-continue | Cherry-pick a root onto an orphan, or resolve the first of two picks with -x. The former omits the root-commit label. The latter must restore the origin option for remaining picks. |
| merge.revert-continue, merge.mainline | Resolve a revert conflict and continue, or revert -m 1 a merge commit. Distinguish the continuation reflog and date display, and record the selected parent in the message. |
| merge.rebase-skip | Conflict on the first of two commits and skip it. Clear REBASE_HEAD on the successful following pick. A final stopped pick has different state. |
| merge.rebase-onto, merge.rebase-continue, merge.rebase-abort | Compare rewritten parents, author, the branch and HEAD reflogs and the state left by finishing or aborting a replay. |

### Publication and faults

`merge_store.zig` locks the index before decoding. It stages replacements
beside their destinations and keeps hard links to prior versions for
rollback. Ref preparation comes before worktree publication. Ref publication
follows worktree, state and index writes. Each successful sequencer step
is a checkpoint. Existing complete loose objects may remain unreachable
after a failure.

`tests/faults.sh` probes the actual syscalls of a two-file change on a
divergent branch, then injects ENOSPC and EIO on writes and EIO on renames
through the final ref publication. It compares failed attempts to the
original repository, retries, checks the successful result against a clean
probe including reflogs and staged OIDs, and runs git fsck --strict.
The first test assumed all injected writes must abort. The existing loose
object writer retries after a failed temporary write. A recovered pwrite
now has to match the complete successful probe.

Atomicity is per file. There is no crash journal. Rollback assumes a
single recoverable fault, hard-link support and no concurrent mutation of
the same files. Moving the branch and reattaching HEAD at rebase finish
are separate ref transactions. A fault between them can require recovery.
The injection matrix covers merge and cherry-pick, not rebase finish.

## Boundaries

* Multiple-base recursive synthesis, true octopus merges and complete ort
  directory/file conflict handling are missing. Complex rename pairs,
  rename/delete, directory renames and extended rename markers can diverge.
  Gitlinks, attributes, filters and custom merge drivers lack full support.
* Diff output for several mixed staged and conflicted paths can differ
  in order, aggregate statistics, quoting and combined hunk boundaries.
  Text alignment inherits the F4 diff limitations. No claim of exhaustive
  xdiff equivalence is made.
* No autostash, rerere, signing, hooks or interactive editor. Merge
  continuation uses the saved message. Config support is limited to the
  local keys read by the implementation. Advice, invalid combinations,
  empty replay messages and unusual revisions can differ.
* Rebase accepts one explicit upstream. Implicit tracking/fork-point
  selection, branch switching as a second argument, patch-ID equivalence,
  notes, the apply backend, interactive todo editing and merge preservation
  are outside this implementation. The todo backup lacks Git's comment
  help. Complete cross-tool resumption and interrupted replay recovery
  have not been verified.

## Verification results

The filtered baseline and final binary produced these summaries in order. Every listed case failed on the archived binary.

```text
pass=0 fail=75 known=0
pass=75 fail=0 known=0
```

The 75 exact differential cases use the prefix `merge.` and the following suffixes.

```text
base  crisscross  fork  file--diff3  file--zdiff3  file--ours  file--theirs
file--union  file-q  file-clean  file-nolf  file-binary  file-objects  read
read-update  combined  ff  noff  clean  ff-only  conflict  add-add
modify-delete  abort  continue  no-commit  squash  squash-diverged  rename
squash-conflict  in-file  pick  pick-n  pick-many  pick-conflict  pick-abort
pick-continue  pick-sequence  pick-rollback  revert  revert-many  revert-n
revert-continue  mainline  pick-root  signoff  rebase  rebase-onto  rebase-ff
rebase-conflict  rebase-abort  rebase-continue  rebase-skip  unborn  redundant
config  log  nonmergeable  file-cap  file-ztrim  file-crlf  file-shared  raw
ff-dirty  ff-staged  ff-untracked  ff-only-orig  pick-mainline
pick-multi-continue  revert-abort  revert-skip  read-dirty  read-dry
base-all-sha256  read-retry
```

The gates ran from the clone root with the same cache and temporary directory exports as above.

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 22/22 tests passed
test success
+- run test 22 pass (22 total) 1s MaxRSS:6M
   +- compile test Debug native success 465ms MaxRSS:156M
```

`zig build diff --summary all`

```text
pass=818 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
+- run bash success 3m
   +- compile exe zigit Debug native cached 9ms MaxRSS:37M
```

`ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all`

```text
faults: pass=188 fail=0
Build Summary: 3/3 steps succeeded
faults success
+- run bash success 1m
   +- compile exe zigit Debug native cached 8ms MaxRSS:37M
```

`zig build upstream --summary all`

```text
Build Summary: 3/3 steps succeeded
upstream success
+- run bash success 5m
   +- compile exe zigit Debug native cached 8ms MaxRSS:37M
```

### Upstream Git 2.43.0

Only the designated F5 commands are routed to ZiGit for these suites. Other commands use built Git for setup and assertions. Counts include fixture tests. Each skip has a reason in `tests/upstream/skips.txt`. The rerere suite is intentionally skipped in full.

| Suite | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| t4200-rerere | 0 | 0 | 34 |
| t6010-merge-base | 12 | 0 | 0 |
| t6403-merge-file | 33 | 0 | 2 |
| t1000-read-tree-m-3way | 82 | 0 | 1 |
| t6400-merge-df | 3 | 0 | 4 |
| t7600-merge | 50 | 0 | 28 |
| t6402-merge-rename | 32 | 0 | 14 |
| t3501-revert-cherry-pick | 17 | 0 | 2 |
| t3505-cherry-pick-empty | 12 | 0 | 0 |
| t3508-cherry-pick-many-commits | 12 | 0 | 2 |
| t3400-rebase | 21 | 0 | 17 |
| t3403-rebase-skip | 8 | 0 | 12 |
| F5 total | 282 | 0 | 116 |
| Full runner | 2117 | 0 | 1562 |
