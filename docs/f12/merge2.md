# F12 merge2

This worker started at `4769e8e` on `swarm/f12-merge2`. The checkout's
Git metadata is read-only. The commits are in the private copy
`.zig-cache/git` and the delivery bundle is `.zig-cache/merge2.bundle`.
Commits use a local Codex identity because the clone had no author configured.

## Rerere

* `rerere`, `status`, `remaining`, `diff`, `clear`, `forget` with literal
  files or directories, and `gc`. The command reads effective config,
  including `-c`. An existing rr-cache implicitly enables recording
  unless `rerere.enabled` overrides it. `rerere.autoupdate` and
  `--[no-]rerere-autoupdate` control staging.
* The parser sorts each pair of conflict sides, drops labels and diff3
  ancestors, and hashes the NUL-terminated pairs with the repository
  hash algorithm. Context stays in the normalized image. MERGE_RR uses
  a tab between the hex ID (optionally suffixed with a variant number)
  and the path, followed by NUL. Replay merges a fresh normalized image
  with preimage and postimage using the existing three-way engine.
  The cache uses preimage, postimage and thisimage with numbered variants.
  GC uses the postimage timestamp for resolved records and preimage
  otherwise, with the gc.rerereResolved and gc.rerereUnresolved cutoffs.
* Conflict and continuation paths include merge, cherry-pick, revert,
  merge-backend rebase and am -3. Three-way apply also tries replay.
  Commit with an explicit message can finish a two-parent merge and
  record the resolution. Reset removes pending state.
* Image writes, MERGE_RR and any replayed worktree file and index updates
  use the F5 batch with exclusive sibling locks and rollback. Rerere runs
  after merge publication. A failed cache transaction leaves the original
  conflicted merge available for retry. A failure during post-commit
  bookkeeping can occur after the ref has advanced. This is per-command
  recovery from an individual I/O failure, without a crash journal.
* Open differences include custom marker sizes, pathspec magic,
  resolve-undo after staging, gaps in variant numbering, unusual nested
  markers, symlinks, linked-worktree shared cache location and concurrent
  writers. Resolving through commit inherits the existing commit option,
  editor and identity limitations. The index codec does not store REUC.
  F5 rename/rename and directory conflicts can fail before recording.

## Range comparisons

`range-diff` takes two ranges, three revisions, or one triple-dot pair.
It accepts `--creation-factor`, `--left-only`, `--right-only`, `--abbrev`,
`--no-notes`, `--no-color`, `--no-dual-color`, `-U`, `--stat` and
`-s`/`--no-patch`. Simple paths after `--` restrict changes. The walker
omits merges. Each comparison uses a textual patch representation with
normalized hunk headers. Identical patches pair first. A rectangular
minimum-cost assignment pairs the remainder, allowing either side to
have unmatched entries. Temporary pairwise diffs share a scratch arena.
The cost matrix itself grows with the product of the unmatched counts.

`format-patch --range-diff=<previous>` emits commentary in a cover letter
or single patch and handles numeric reroll headings. Notes are always
off. Color, full diff option parsing, root-series commentary, complex
revision expressions, and full pathspecs are outside this implementation.
Ambiguous assignments, repeated patches, binary changes, non-ASCII path
quoting, unusual whitespace and large stat graphs may differ from Git.

## Merge strategies

* `merge -s ours` keeps the current tree and makes a merge commit.
  `merge-ours` checks whether the index matches HEAD. `--into-name`
  supplies a destination for the default title. `-s resolve` uses the
  three-way engine with the in-index merge output for trivial cases.
* Multi-head merges reduce tips to independent heads in input order.
  A clean octopus merge folds each side into a private index and replaces
  the worktree once. An initial fast-forward can drop a redundant HEAD
  from the final parents. This path requires a single base per step.
  It does not publish unresolved octopus state or handle octopus
  --no-commit, --squash or --log. Mixed ref kinds, file-level fallback
  messages and intermediate loose objects can differ from Git.
* `-s subtree` handles a single unambiguous directory.
  `-X subtree=<path>` adds or removes a prefix in the trees before
  merging. Full subtree scoring, rename handling specific to resolve,
  custom strategies and multiple strategy retries are missing.

## Reproductions and cross-checks

All differential cases are in `tests/cases.d/merge2.sh` and use exact
mode. The harness compares stdout, stderr, exit status and repository
snapshots. The rerere cases additionally dump cache bytes, MERGE_RR,
worktree contents and staged object IDs. The strategy cases inspect
parents, messages, index and selected reflogs. Examples below use the
fixture helpers from the differential scripts.

| Fixture and command | Observation and correction |
| --- | --- |
| merge_history, enable rerere, merge side, resolve f and run rerere, reset --hard, merge side | F5 rollback links were still present when a second batch replaced f. Release completed batch backups before replay. |
| rr_start, write fixed to f, git rerere, rerere forget f | Forget must recreate thisimage from the stages, remove postimage and register the path again. |
| rr_start, merge --abort or reset --hard | Remove MERGE_RR and AUTO_MERGE but preserve the unresolved preimage. Explicit rerere clear removes the unresolved image. |
| merge_history, cherry-pick side, cherry-pick --abort | Git preserves the unresolved preimage on this abort too. |
| merge_history, format-patch -1 side --stdout, am -3 the result | Emit the recording notice before the merge failure diagnostic. |
| rr_start, write fixed to f, commit -qam resolved | Stage each path once, preserve both parents and record the postimage. |
| rr_series, range-diff v1...v2 | Pair identical textual patches despite a changed subject. Show a separate inner hunk for a content change. |
| merge_history, range-diff --creation-factor=999 master...side | High creation cost pairs changes that default weighting displays separately. |

The fault script traces rerere with a three-stage fixture and again
after writing a resolution. For every image or metadata write it injects
ENOSPC and EIO, and for renames EIO. It compares the failed repository
to the untouched fixture, retries, then compares to a successful probe.
Strace ordinals are per process. This sandbox denied ptrace, so the runs
used `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"`.

## Shared changes and handoff

* `src/main.zig` dispatches commands. `src/diff.zig` has a default-on
  switch for hunk function context so rerere diff can omit it.
  `src/merge_store.zig` releases rollback links at successful finish.
* `src/cmd_merge.zig`, `src/sequencer*.zig`, `src/cmd_checkout.zig`,
  `src/cmd_commit.zig`, `src/cmd_patch.zig` and `src/patch_am.zig`
  connect the operations described above. `src/patch_format.zig`
  accepts the previous range and places commentary. No object, index,
  refs or config codec changes were needed.
* The runner sends merge and rerere in t4200 to ZiGit, using Git for
  fixture setup including commit and merge-recursive. t3206 sends
  range-diff and format-patch to ZiGit. t7602, t7603 and t7605 route
  merge. Totals include setup. Each skip is in the manifest. Previously
  skipped rerere checks in t4108 and t4150 are enabled.
* Work stopped after the core strategy subset to reserve the full
  serial verification window. Remaining merge helpers, signing and its
  creation fault probes, mailmap, hook run, column, request-pull,
  mergetool and difftool are deferred. Their upstream scripts were not
  added. No Git executable is used by ZiGit for the new functionality.

## Verification

The differential filter was `^merge2\.`. The case list is in
`tests/cases.d/merge2.sh`. It covers recording, inspection, expiration,
forgetting and reuse with both autoupdate overrides, SHA-256, diff3,
commit, abort and resume, all three range forms, single-commit selectors,
filtering, abbreviation, weighting, stat output, commentary, cover
letters, strategy selection, fast-forward policy, title generation,
octopus parent reduction, standalone merge-ours and subtree prefixes.

```text
$ git archive 4769e8e | tar -x -C .zig-cache/before
$ (cd .zig-cache/before && nice zig build)
$ bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^merge2\.'
pass=0 fail=46 known=0
$ nice zig build
$ bash tests/diff.sh zig-out/bin/zigit '^merge2\.'
pass=46 fail=0 known=0
```

Selected upstream output, including previously routed scripts whose skip
lists changed, and the aggregate from summing all TAP counts follow.
The t0034 prerequisite skip has no TAP counts.

```text
t4150-am: 74 passed, 0 failed, 13 skipped
t4108-apply-threeway: 15 passed, 0 failed, 0 skipped
t0034-root-safe-directory: skipped (requires GIT_TEST_ALLOW_SUDO=YES)
t3206-range-diff: 36 passed, 0 failed, 8 skipped
t4200-rerere: 33 passed, 0 failed, 1 skipped
t7600-merge: 52 passed, 0 failed, 26 skipped
t7602-merge-octopus-many: 5 passed, 0 failed, 0 skipped
t7603-merge-reduce-heads: 10 passed, 0 failed, 3 skipped
t7605-merge-resolve: 4 passed, 0 failed, 0 skipped
206 scripts: 10008 passed, 0 failed, 2374 skipped
```

The runs used Zig 0.16.0 with `TMPDIR=$PWD/.zig-cache` and
`ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-cache/global`. Each ran separately with
`nice`. The four existing known cases exercise corrupt objects.

```text
nice zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
nice zig build diff --summary all
pass=1402 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
nice zig build faults --summary all
faults: pass=366 fail=0
Build Summary: 3/3 steps succeeded
faults success
nice zig build upstream --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
```
