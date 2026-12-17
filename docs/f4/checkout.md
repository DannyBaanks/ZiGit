# F4 checkout

Git 2.43.0 on Linux is the test oracle. ZiGit uses the loose object reader,
the index codec, local config and the files ref backend. No command starts Git.
The behavior references are the Git 2.43.0 manuals for checkout-index, read-tree,
branch, checkout, switch, restore and reset, including the two-tree carry-forward
table in git-read-tree.

## Scope

| Command | Exercised behavior |
| --- | --- |
| checkout-index | Named paths, -a, -f, -q, -u, --stdin and --prefix. The parser also accepts -z. Create parents, replace file/directory obstacles under force, write executable modes and symlink targets, emulate links with core.symlinks=false. Stat comparison uses core.filemode. |
| read-tree | One- and two-tree -m, -u, -i, --reset. Existing plain, --empty and --prefix handling stays in cmd_index. |
| branch | Local listing, -l, -a, -v, --show-current, creation from a commit or current branch, --create-reflog, -f, -d against HEAD, -D, -m/-M and -c/-C with source reflog history. Checks direct HEADs of peer worktrees. |
| switch and checkout | Named branches, previous branch, detached commits and advice, -c/-C or -b/-B, -f, -q, basic --orphan, checkout -l. A normal switch compares the old tree, index and target before writing. Local changes on unaffected paths carry across. |
| checkout paths and restore | Literal files and directory prefixes, including subdirectory-relative paths. Checkout overlays the selected tree or restores from the index. Restore supports --source, --staged and --worktree, including removal of paths absent from the selected tree. |
| reset | --soft, --mixed, --hard, -q and commit plus -- paths. Whole resets update ORIG_HEAD and HEAD. Path resets update the index without moving HEAD. |

The command entry and worktree plan are in `src/cmd_checkout.zig`. Branch
operations and commit summaries are in `src/checkout_branch.zig`.
`src/main.zig` only dispatches. `src/cmd_index.zig` exports State, factors out
its initialization, and exposes existing path, stat, lock diagnostic and tree
helpers. `src/cmd_refs.zig` exports the transaction constructor.
`src/refs.zig` adds opt-in source log inheritance and packed-refs creation
on branch deletion. No index format or object format changes.

Regular files are written to an exclusive sibling temporary and published
by rename when replacing, or with no-clobber publication otherwise.
Symlink replacement uses the Zig atomic symlink helper. Index and ref
updates use their existing exclusive locks. The unit of atomicity is a
single file. There is no rollback across separate files, index, branch
and HEAD. A later I/O or ref-lock failure can leave earlier complete
updates visible. Forced directory removal can precede publication.
Leading-component checks reject symlinks but cannot exclude a concurrent
process replacing a directory between checks.

## Reproductions and differential coverage

Use `bash tests/diff.sh zig-out/bin/zigit '^checkout\.'`. The exact scripts
in `tests/cases.d/checkout.sh` use a main branch with two commits. The first
is also named old. File a changes, d/b stays fixed and n is added in main.
They compare diagnostics and status, inspect worktree bytes and modes, and
use Git to read index entries, object names and reflogs. Examples below
start in independent copies of that history.

| Reproduction | Observation and fix |
| --- | --- |
| `rm a && git checkout-index -u a && git diff-files --name-only` | Stat fields must describe the published inode. Refresh after publication. |
| `rm -r d && ln -s . d && git checkout-index -af` | Replace the leading link before creating children. |
| `echo dirty >a && git read-tree -m HEAD old` | Even without -u, reject a dirty affected entry. Use -i to skip checking the worktree. |
| `echo staged >a && git add a && git read-tree -mu HEAD old` | A staged conflict has a different message from a dirty worktree. |
| `git switch old && mkdir n && touch n/extra && git switch main` | Preflight untracked descendants before modifying any files. |
| `git rm n && echo local >n && git switch old` | A recreated path after staged deletion produces a removal warning. |
| `git branch -d old` | Deleting a loose branch also creates a packed-refs header when missing. |
| `git branch -c backup && git branch -m renamed` | Preserve log history and record both HEAD transitions when renaming the active branch. Release the original HEAD lock before retargeting. |
| `git branch topic && git checkout -b next` | The implicit start in the new branch logs is main for branch and HEAD for checkout. |
| `git worktree add linked old && git switch old` | Refuse a branch already selected by another worktree. |
| `echo new >a && git add a && git update-index --skip-worktree a && git reset --mixed` | Carry the skip bit to the replacement entry and omit the path from the refresh report. |
| `git reset --hard missing` | Do not interpret a missing revision as an implicit path. |
| `git switch --orphan empty` | Clear tracked paths on orphan switch. Checkout --orphan retains the starting snapshot. |

A bare repository with a linked worktree gave an additional regression.
After `git clone --bare . bare` and `git -C bare worktree add --detach ../secondary main`,
`git -C secondary branch -D main` must succeed. The bare HEAD does not reserve
a branch for a checked-out worktree.

## Limits

- Three-tree read-tree, checkout -m and restore conflict reconstruction
  require F5. No resolution of conflicted stages, resolve-undo or interactive patches.
- Ignore rules belong to F3. Ignored files are treated as untracked.
  No filters, attributes, sparse-index machinery, recursive submodules or
  packed object lookup. Existing gitlink directories can be retained.
- No tracking setup, upstream-aware deletion, migration of branch config,
  linked HEAD rewrites, bisect/rebase occupancy, column formatting, custom
  sort, full globbing or branch descriptions. Detached listings use a short
  object ID even when Git can recover a symbolic label.
- No full pathspec language, checkout-index --temp/--stage or symlinked
  export prefix. No reset --merge/--keep/-N. Combined or invalid options,
  ambiguous refs and paths, conflict reporting for unusual file/directory
  transitions, encoding conversion, summaries, and advice can differ.
  Local status lines are a limited comparison of mode and blob contents.
- The runner routes the new commands globally. Other commands such as
  commit and status use the built oracle. Leading git -c invocations still
  go to Git under the existing wrapper. Counts include setup and cleanup.
  The manifest records exclusions, including filesystem prerequisites
  and cat-file's unsupported relative revisions in t2070. t1000 is
  three-way merge coverage and was left to F5.

## Verification

Zig 0.16.0, Git 2.43.0. TMPDIR and ZIG_GLOBAL_CACHE_DIR were under
`.zig-cache`. The checkout's .git was read-only, so commits on
`swarm/f4-checkout` use `GIT_DIR=.zig-cache/git` copied from the clone.
The handoff is `.zig-cache/checkout.bundle`.

All 59 checkout cases compare exact output, exit code and repository
snapshot. The negative control used the same scripts against a fresh
`git archive 633fbaa` build under `.zig-cache/before`.

```text
pass=0 fail=59 known=0
```

The additional fault cases inject ENOSPC and EIO during checkout-index -fu.
They check the dirty file and original index, absence of temporary files and
locks, then a clean retry verified by Git diff-files. The baseline failed
both retry checks because checkout-index was unavailable.

```text
faults: pass=116 fail=2
  checkout/ENOSPC
  checkout/EIO
```

The upstream output below includes the added scripts. Totals sum test-lib
counts from the full run and the added subset.

```text
t2000-conflict-when-checking-files-out: 13 passed, 0 failed, 1 skipped
t2006-checkout-index-basic: 4 passed, 0 failed, 4 skipped
t2007-checkout-symlink: 4 passed, 0 failed, 0 skipped
t2008-checkout-subdir: 9 passed, 0 failed, 0 skipped
t2009-checkout-statinfo: 3 passed, 0 failed, 0 skipped
t2014-checkout-switch: 4 passed, 0 failed, 0 skipped
t2060-switch: 13 passed, 0 failed, 3 skipped
t2070-restore: 6 passed, 0 failed, 9 skipped
t7102-reset: 33 passed, 0 failed, 4 skipped
t3200-branch: 69 passed, 0 failed, 95 skipped
Upstream total: 778 passed, 0 failed, 391 skipped
Checkout scripts: 158 passed, 0 failed, 116 skipped
```

Final gate output for `zig build test --summary all`, `zig build diff`
and `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults`
follows. The upstream gate above used `zig build upstream`.

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=415 fail=0 known=4
refs: 85 ZiGit injections, 74 Git injections
faults: pass=118 fail=0
```
