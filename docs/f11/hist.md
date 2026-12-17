# F11 history tools

Worker `hist2` on `swarm/f11-hist`, based on
`4690324c17472bea50d7430ec4f2df3c8b3999c0`. The sandbox mounts the
clone's Git metadata read-only. Commits use a private copy in
`.zig-cache/git` with the worktree in this clone. The handoff is
`.zig-cache/hist2.bundle`. Nothing was pushed.

Git 2.43.0 supplied the expected output, fixtures and upstream tests.
ZiGit uses the repository's Zig libraries. External commands for
`bisect run` and an explicitly configured notes editor are user input.

## Implemented

* `blame` and `annotate` follow unchanged lines through parent diffs
  and detect renames. Worktree input uses the index and clean conversion.
  Revision input includes boundaries, ranges, `--first-parent` and
  `--reverse`. Multiple `-L` selections support numbers, offsets, regular
  expressions and `:function`. Formatting includes `-l -s -e -t -n -f -c`,
  `-p`, `--porcelain`, `--line-porcelain`, `--incremental`, `--root`,
  `-b`, `--abbrev`, `--date` and `--contents`. Matching includes `-w`,
  `-M[score]`, repeated `-C[score]`, `--ignore-rev` and
  `--ignore-revs-file`. Read blame.date, showEmail, blankBoundary,
  showRoot, ignoreRevsFile, markIgnoredLines and markUnblamableLines.
* `bisect start`, good/bad, old/new, custom terms, next, skip, terms,
  log, replay, reset, view/visualize through the log walker and run.
  Supports path filters, `--first-parent`, `--no-checkout` and bare
  repositories. The walker excludes good tips and counts selected
  ancestors once at joins. It ranks by the smaller side of the partition,
  with separate tie and retry handling when commits have been skipped.
  Sessions reload refs/bisect and BISECT_START, LOG, NAMES, TERMS,
  FIRST_PARENT, HEAD, EXPECTED_REV, ANCESTORS_OK and RUN as applicable.
* `notes` list, show, get-ref, add, append, copy, remove, prune, edit
  with a supplied message and merge. Includes stdin copy and removal,
  `-m`, `-F`, blob reuse, separators, stripspace, empty notes, overwrite
  checks and prune dry runs. Read flat and nested notes, combine duplicate
  object keys, retain unrelated entries and write flat or fanout trees.
  Manual merges use NOTES_MERGE_PARTIAL, NOTES_MERGE_REF and files in
  NOTES_MERGE_WORKTREE, with `--commit` and `--abort`. Also supports
  ours, theirs, union and cat_sort_uniq. Ref selection includes `--ref`,
  core.notesRef and GIT_NOTES_REF. Log and show honor notes.displayRef,
  GIT_NOTES_DISPLAY_REF, `--notes[=ref]`, `--no-notes` and `%N`.
* `show-branch` tracks branch membership and names across the DAG,
  with branch patterns, local and remote refs, list, current, sparse,
  topics, more, date and topo order, name controls, color, reflog counts,
  merge-base, independent and showbranch.default.
* `cherry` compares non-merge commits on opposite sides of the range.
  It normalizes context, edits, paths and modes and compares object IDs
  for binaries and gitlinks. Supports tracking branches, explicit
  upstream, head and limit, verbosity and abbreviation. `whatchanged`
  uses log with a raw diff and excludes merges by default.
* `fmt-merge-msg` parses FETCH_HEAD records from stdin or a file,
  reduces redundant tips, groups sources, adds destination names,
  includes annotated tag text and supports `-m`, `--into-name`,
  `--log[=n]`, `--no-log`, merge.log and merge.suppressDest.
  `mktag` checks headers, tag names, identities and the referenced
  object's type, with strict and warning modes, before storing the tag.
* `merge-tree` uses a private index and the three-way merge engine.
  The two-tip mode writes objects and reports the tree ID, stages and
  messages. Includes rename and directory conflicts, `--merge-base`,
  `--allow-unrelated-histories`, `--name-only`, `--[no-]messages`, `-z`,
  `--stdin`, `-Xours` and `-Xtheirs`. The three-tree trivial mode
  prints entries and unified hunks without storing merged blobs.

## Shared changes

* `main.zig` adds dispatch only. `diff.split`, `cli_config.unquote`,
  `cmd_commit.cleanup`, `log_date.relative` and
  `plumbing_refs.versionOrder` are public for reuse.
* `cmd_index.zig` has an opt-in missing subtree diagnostic for bisect.
  `merge_store.Batch` can publish state files without an index and can
  request atomic ref publication. This reuses exclusive locks, rename,
  rollback links and ref transactions for notes and bisect.
* `cmd_log.zig` selects and prints notes. `history_show.zig` requests
  abbreviated raw object IDs from diff-tree.
* `merge.zig` exposes move detection and relocation. The existing
  checkout entry point delegates to a variant that can leave its result
  in a private index, collect structured messages and select a file
  merge preference. Existing checkout callers retain their defaults.

## Differential coverage and corrections

All cases live in `tests/cases.d/hist2.sh` in exact mode. Git builds
the fixtures. The harness compares stdout, stderr, exit status and its
repository snapshot. Individual cases also print state files, ref logs
or objects and compare the index where relevant.

| Case group | Passed | Main checks |
| --- | ---: | --- |
| blame and annotate | 24 | Formats, ranges, boundaries, ignored revisions, worktree, moves, copies, SHA-256 |
| bisect | 10 | State bytes, paths, terms, DAG, checkout, skip, run, view and replay |
| notes | 15 | Object IDs, ref logs, manual resolution, abort, strategies, log, show and SHA-256 |
| show-branch | 4 | Reachability, list, color, sparse, bases, reflogs |
| cherry | 4 | Cherry-picked equivalent, tracking, invalid and missing upstream |
| whatchanged | 2 | Merge exclusion, raw output and path-limited patch |
| fmt-merge-msg | 3 | Local and remote descriptions, shortlog, malformed input |
| mktag | 6 | Written bytes, malformed headers, type, name, tagger and severity |
| merge-tree | 11 | Dirty checkout preservation, conflict bytes, NUL, stdin, rename, directory, unrelated and trivial |

The negative control used a separate build from `git archive 4690324`
under `.zig-cache/before`. The base lacks these commands and the new
log/show handling. Every new case failed on that binary.

```text
nice bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^hist2\.'
pass=0 fail=79 known=0
```

Examples of discrepancies corrected during development follow. The
fixture names refer to shell fragments in the differential file.

* In hist2_fixture, compare `blame --abbrev=30 HEAD -- f` and
  `blame --abbrev=30 ^HEAD -- f`. Non-boundary IDs use the extra
  alignment column. At full width a caret takes one digit's place.
* In hist2_chain, run `bisect start --no-checkout HEAD HEAD~3`.
  The three-candidate tie selects the second candidate. The state
  includes BISECT_HEAD and an initially absent packed-refs gains its
  header. With a single candidate left, skips outside the range must
  not turn the result into an ambiguous set.
* Removing a required loose subtree from a trial commit before
  `bisect start` must identify that tree in the fatal diagnostic.
  Upstream t6030 exercises both start and trial tree failures.
* Place two distinct note blobs at the flat and split paths for one
  object in a notes tree, then run `notes show <object>`. The reader
  combines the text without publishing a new object during the read.
  See t3303 for nested and mixed subtree fixtures.
* In hist2_sides, run `show-branch --reflog=2` with a fixed
  GIT_TEST_DATE_NOW. Relative times and the descriptions of older
  tips need separate reflog records. For `whatchanged -1`, passing
  the raw diff through unchanged had printed full object IDs.
* Rename one file to two different paths on separate branches and
  append competing lines. `merge-tree -z master topic` must report
  the original stage and both new paths with the same merged blob.
  For rename/add, edits to the source must be combined before merging
  the destination. For a file replaced by a directory opposite a
  modification, preserve the modified file under a suffixed name.
  The rename and directory cases and t4301 cover these distinctions.

## Limits

* Blame uses the existing regex engine and default hunk headers.
  Grafts, language-specific userdiff rules, mailmap and blame coloring
  are outside this implementation. Move and copy search uses contiguous
  blocks and alphanumeric thresholds. Competing sources can differ
  from Git's scoring. Ignored edits use shared byte pairs and proximity.
  Reverse walks through multiple branches, incremental ordering under
  skewed clocks, Unicode column widths and unusual date forms need
  more coverage. Synthetic identities use UTC. Long histories and
  repeated copy scans can retain substantial command-arena memory.
* Bisect matches the tested DAGs. Tie order on larger criss-cross
  histories and path simplification across several merges remain
  uncertain. Replacing a session resets the old one before saving the
  new one. Rollback covers individual publications, not process death
  between commands. Visualization is text only.
* Notes writes choose at most one fanout level. Very large or unusual
  mixed trees can serialize differently. Interactive edit and rewrite
  hooks are outside scope. Add and append can use GIT_EDITOR.
  Modify/delete notes conflicts and competing linked-worktree merges
  need more coverage.
* Show-branch limits membership to 29 tips and accepts a reflog count
  without date or offset syntax. Cherry's internal key is for equality
  only. Complex refspecs, diff drivers, renames and repeated context
  can affect equivalence. Whatchanged inherits the log option subset.
  Merge message generation omits contributor credits, branch descriptions
  and signature verification. Mktag does not implement every fsck severity
  override or malformed-identity diagnostic.
* Merge-tree chooses one merge base for criss-cross histories. Recursive
  virtual bases, ambiguous directory splits, custom merge drivers,
  submodule conflicts and strategy options beyond ours/theirs remain
  open. Trivial output is intended for ordinary file trees. The command
  arena retains earlier stdin requests. Unsupported options across
  these commands can receive shorter usage diagnostics than Git.

## Fault injection

Ptrace was unavailable. The full fault run used the repository's Linux
seccomp helper through ZIGIT_FAULT_INJECTOR. The new probes exercise
`bisect start --no-checkout HEAD HEAD~2` and `notes append -m second`
with an existing note. Trace ordinals are counted separately by PID and
syscall for strace. Failed publication must restore the original hashes of
all non-object Git files. Retry must produce the successful state and pass
`git fsck --strict` with no leftover locks or temporary files. As in
ordinary object writes, the loose-object fallback can recover from a
single failed write. The probe then requires the successful state.
A failed ref transaction may leave complete unreachable objects.

## Upstream routing

The new suites run the indicated command through ZiGit. Notes scripts
also route log and show. Fixture creation and unrelated commands use
the built Git. Counts include upstream setup and cleanup. Each explicit
skip has its own reason in `tests/upstream/skips.txt`.

* t8001 and t8002 skip grafts and the Fortran userdiff driver.
* t3301 skips interactive edit cases and dependent fixtures, two
  format-patch cases belonging to the patch worker and rewrite hooks.
* t3302 skips the disabled EXPENSIVE fixtures and their dependents.

```text
t8001-annotate: 115 passed, 0 failed, 2 skipped
t8002-blame: 129 passed, 0 failed, 2 skipped
t8003-blame-corner-cases: 30 passed, 0 failed, 0 skipped
t8004-blame-with-conflicts: 3 passed, 0 failed, 0 skipped
t8008-blame-formats: 5 passed, 0 failed, 0 skipped
t8009-blame-vs-topicbranches: 2 passed, 0 failed, 0 skipped
t8011-blame-split-file: 10 passed, 0 failed, 0 skipped
t8013-blame-ignore-revs: 15 passed, 0 failed, 0 skipped
t6030-bisect-porcelain: 95 passed, 0 failed, 0 skipped
t3301-notes: 130 passed, 0 failed, 18 skipped
t3302-notes-index-expensive: 3 passed, 0 failed, 9 skipped
t3303-notes-subtrees: 23 passed, 0 failed, 0 skipped
t3304-notes-mixed: 6 passed, 0 failed, 0 skipped
t3305-notes-fanout: 7 passed, 0 failed, 0 skipped
t3306-notes-prune: 12 passed, 0 failed, 0 skipped
t3202-show-branch: 25 passed, 0 failed, 0 skipped
t4301-merge-tree-write-tree: 36 passed, 0 failed, 0 skipped
F11 history: 17 scripts: 646 passed, 0 failed, 31 skipped
```

## Full gates

Ran serially with `nice`, `-j1`, `--summary all` and both TMPDIR and
ZIG_GLOBAL_CACHE_DIR under `.zig-cache`. The four known differences
in the differential suite are pre-existing corrupt-object checks.
The 42 history fault probes are included in the full fault count.

```text
nice zig build -j1 test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
+- run test 23 pass (23 total) 1s MaxRSS:6M
   +- compile test Debug native success 423ms MaxRSS:160M

nice zig build -j1 diff --summary all
pass=1127 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
+- run bash success 1m
   +- compile exe zigit Debug native cached 9ms MaxRSS:37M

nice zig build -j1 faults --summary all
faults: pass=313 fail=0
Build Summary: 3/3 steps succeeded
faults success
+- run bash success 2m
   +- compile exe zigit Debug native cached 8ms MaxRSS:38M

nice zig build -j1 upstream --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
+- run bash success 9m
   +- compile exe zigit Debug native cached 8ms MaxRSS:37M

F11 history: 17 scripts: 646 passed, 0 failed, 31 skipped
All TAP suites: 129 scripts: 7851 passed, 0 failed, 2045 skipped
```

The totals sum the per-script TAP counts. The separate whole-suite
skip for t0034-root-safe-directory requires GIT_TEST_ALLOW_SUDO=YES
and supplies no TAP counts.
