# F12 submodules

Branch `swarm/f12-sub` starts at `4769e8e`. The sandbox protects the
checkout's Git metadata. Commits live in `.zig-cache/git` and the handoff
is `.zig-cache/sub.bundle`. Git 2.43.0 supplies fixtures and expected
results. Repository operations use ZiGit's own Zig 0.16 libraries or
re-enter the current executable with repository-specific environment
variables removed. Only `foreach` invokes the caller's command.

## Commands

* [sub.zig](../../src/sub.zig) reads `.gitmodules` with the config parser,
  falling back to a stage-zero index blob or HEAD when the file is missing.
  It reads name, path, URL, branch, update, shallow, ignore and
  fetchRecurseSubmodules. `submodule--helper is-active` checks the
  per-name active setting, then repeated `submodule.active` pathspecs
  including exclusions, then the configured URL. The config helpers also
  expose historical lookup by name or path and file edits for t7411.
* [cmd_sub.zig](../../src/cmd_sub.zig) handles `submodule` and `status`
  with `--cached` and `--recursive`, `init`, `deinit [-f] (--all | <paths>)`,
  `sync`, `set-branch -b <branch>` or `--default`, `set-url`,
  `absorbgitdirs`, and `foreach`. Recursive visits preserve display paths.
  Single-string foreach runs through the shell with name, sm_path, path,
  displaypath, sha1 and toplevel. Multiple arguments run directly.
* `update` supports `--init`, `--recursive`, `--remote`, `-N/--no-fetch`,
  `--checkout`, `--merge`, `--rebase`, `-f`, `-q` and the configured
  method including `none`. Initial population checks out the recorded
  commit detached. Remote update honors the tracking branch including
  `.`. A failed checkout allows later paths to run and sets a failing exit
  code. Merge and rebase failures stop the operation.
* [sub_store.zig](../../src/sub_store.zig) implements local
  `add [-f] [--name <name>] [-b <branch>] <url> [<path>]`. It resolves
  relative URLs, supports an existing embedded repository and stages
  both the gitlink and the edited `.gitmodules`. New clones use
  `$GIT_DIR/modules/<name>` with reciprocal relative paths in the gitfile
  and `core.worktree`. Absorption also repairs the nested gitfile left
  pointing at a relocated parent. Deinit checks for local and staged
  changes and preserves the repository for a subsequent update.
* [sub_summary.zig](../../src/sub_summary.zig) uses the history walker for
  `summary [--cached | --files] [-n <limit>] [<commit>] [<paths>]`.
  [sub_diff.zig](../../src/sub_diff.zig) separates changed HEAD, modified
  files and untracked files for long, short and porcelain status, including
  v2. It handles `status.submoduleSummary`, `diff.submodule`,
  `--submodule[=short|log|diff]`, `diff.ignoreSubmodules`, per-module
  ignore and `--ignore-submodules[=none|untracked|dirty|all]`.
* Local `clone --recurse-submodules[=<pathspec>]` records active patterns
  and runs recursive update after checkout. [sub_recurse.zig](../../src/sub_recurse.zig)
  handles local `fetch --[no-]recurse-submodules`, `on-demand`,
  `--no-write-fetch-head`, `fetch.recurseSubmodules`, per-module fetch
  settings and `submodule.recurse`. Checkout, switch, hard reset and
  read-tree with worktree updates can transition populated active
  submodules recursively using child read-tree and detached HEAD updates.
  `ls-files --recurse-submodules` expands active indexes in memory.
  `grep --recurse-submodules` searches working files, staged blobs
  (`--cached`) and revision trees through the child object databases.
  It honors `submodule.recurse` and `--no-recurse-submodules`, retaining
  the parent's print order even when index lookup requires a different
  sort. `--untracked` is incompatible with recursion.
* [sub_push.zig](../../src/sub_push.zig) implements local
  `push --recurse-submodules=check|on-demand|no`,
  `--no-recurse-submodules` and `push.recurseSubmodules`. It walks outgoing
  commits excluding advertised remote history and checks changed
  gitlinks against child remote-tracking refs. On demand it pushes the
  child, then checks reachability again before sending parent updates.
  The tests use only temporary local bare receive repositories.
* `worktree add --detach` creates an empty gitlink directory. A later
  `submodule update --init` populates it with a separate repository under
  the linked worktree's private Git directory.
* [sub_files.zig](../../src/sub_files.zig) handles a single gitlink
  argument to `mv` or `rm`. It stages the path or section change, guards
  unstaged edits to `.gitmodules`, adjusts reciprocal paths on move and
  preserves the worktree and mapping for `rm --cached`. Regular `add`
  can stage an embedded repository and honors `--no-warn-embedded-repo`.

## Boundaries and write failures

Names with a `..` component using either slash are refused or ignored.
The parser warns about option-like paths and URLs. Module operations
check path components for symlinks and reject symlinked `.gitmodules`.
Submodule clone inherits protocol policy from the environment and
non-repository configuration. The default `protocol.file.allow=user`
denies a nested clone. Pass `-c protocol.file.allow=always` for a trusted
local fixture. A superproject-local setting alone does not grant access.
Custom `!cmd` updates are refused even from local config, where Git
normally permits them.

Mutable files use exclusive sibling locks. Add prepares the index,
`.gitmodules` and local config before publishing. On a later rename error
it restores published files and removes a newly created clone. Absorption
prepares the gitfile and config locks before moving the directory with
no replacement. The config lock moves with the repository. Publishing
config last lets a failure unwind the new marker and move the old
directory back with its original config intact. Repositories with linked
worktrees are refused. This rollback covers one operation on one module.
It cannot guarantee recovery from process death or an additional failure
during rollback. Empty parent directories and unreachable immutable blobs
can remain. Recursive transitions do not form a single transaction across
repositories.

The probes in `tests/faults.sh` use an embedded child and pre-store the
immutable add blob to isolate metadata writes. They inject ENOSPC on
writes before publication and EIO at the renames, counting each syscall
per PID. They check both original configs, the original directory, absence
of lock files and partial publication, then retry and verify the gitlink
and child with Git. Ptrace is unavailable here, so the full fault gate
uses `ZIGIT_FAULT_INJECTOR=$PWD/tests/refsfaults_inject.py` (seccomp).

## Integration points

`main.zig` only adds dispatch. `cmd_transport.zig` parses recursion flags,
hands off after clone and fetch and before push, and preserves the origin URL for a clone
of `.`. `cmd_checkout.zig` passes recursion to the transition,
`cmd_index.zig` to ls-files. `grep.zig` requests the nested file view.
`cmd_wt.zig` omits a spurious reset reflog entry for detached worktrees.
`cmd_worktree.zig`, `worktree.zig` and
`wt_files.zig` route embedded add and direct rm/mv. `cmd_diff.zig`,
`diff_output.zig`, `merge_diff.zig` and `status.zig` pass options, carry
dirty flags and render gitlink changes including combined diffs.
The object, tree, commit, config, refs and index libraries are unchanged.

## Differential evidence and reproductions

[tests/cases.d/sub.sh](../../tests/cases.d/sub.sh) contains the fixtures.
The common fixture has a repository `u` with tracked file `f` and a sibling
superproject `p`. Start in `p` with the following commands.

```sh
git -c protocol.file.allow=always submodule add -q --name lib ../u d/x
git commit -qm link
```

Each row starts again from that fixture unless indicated. Use Git 2.43
and ZiGit in separate copies for the command under test.

| Reproduction | Behavior fixed or added |
| --- | --- |
| In an empty parent, `git config protocol.file.allow always && git submodule add ../u x` | Nested clone still refuses file access. The same setting passed with `-c` permits it. |
| In an empty parent, `git submodule add --name a/../b ../u x` | Reject the unsafe name before creating a repository. |
| `git submodule deinit -q --all && git config -f .gitmodules submodule.lib.url -oops && git submodule init` | Ignore the option-like URL with a warning. Repeat with path, a suspect section name or `update=!touch unsafe` for the other parser checks. |
| `rm .gitmodules && git submodule status` | Look up the mapping from the index. |
| `git clone -q . second && git -C second config remote.origin.url` | Preserve the final `/.` on the absolute origin used to resolve relative URLs. |
| In an empty parent, `mv ../u src && git submodule add -q --name a/b ./src && git submodule absorbgitdirs && cat src/.git` | Move an embedded repository to the name-based directory and connect both relative paths. Running absorption again is a no-op. |
| `touch d/x/new && git status --short && git status --porcelain=v2` | Report untracked content separately from HEAD movement. Append to `d/x/f` to see the modified bit too. |
| `git -C d/x commit --allow-empty -qm second && git diff --submodule=log` | Read the child history and print commit direction and subject. `git submodule summary -n 1` limits the list. |
| `git branch old && echo second >d/x/f && git -C d/x commit -qam second && git add d/x && git commit -qm second && git switch --recurse-submodules old` | Transition both the nested worktree and its detached HEAD. Equivalent cases exercise checkout, hard reset and read-tree. |
| With two links needing checkout, modify a file that would be overwritten in the first, then `git submodule update` | Return failure and still update the second. The exact two-link setup is `sub-update-continue`. |
| `git mv d/x moved && cat moved/.git .gitmodules` | Stage the new path while retaining the logical name. `git rm d/x` on the original fixture removes its section, while `--cached` keeps it. |

Additional reproductions use the same parent fixture.

* `git worktree add -q --detach ../linked HEAD` followed by
  `git -C ../linked -c protocol.file.allow=always submodule update --init`
  exposed an extra reset line in `.git/worktrees/linked/logs/HEAD`.
  The detached reflog now has only the creation entry. The case also
  verifies the linked gitfile, core.worktree and both child HEAD states.
* `echo first >d/x.txt && git add d/x.txt && git grep --cached --recurse-submodules first`
  exposed a missing sibling after index expansion. Print the child before
  the sibling and search both. Other grep cases distinguish staged,
  worktree, nested and historical content and the untracked refusal.
* In the `sub_push` fixture, commit in the child and record its new HEAD
  in the parent. `git push --recurse-submodules=check origin master`
  refuses the parent update including the local receiver's EOF diagnostic.
  Reset the child to its parent and record the old gitlink again to
  exercise the intermediate-commit check. On-demand tests cover success,
  an already published child, configuration and a child branch that
  still omits the required commit after push.

The other exact cases cover activation and exclusions, initialization,
dirty deinit and rm refusals, recursive foreach and stop-on-error,
set-branch and sync, fresh clone and reactivation, checkout, merge,
rebase, remote and disabled updates, cached and files summaries,
inline and combined diff, ignore modes, status summaries, embedded
warnings, recursive ls-files and explicit, configured and on-demand
fetch. The harness checks stderr, stdout, status and its filesystem
snapshot. Fixtures normalize their sandbox prefixes in config and HEAD
files. Where Git and ZiGit store objects differently, the case compares
observable state such as refs, checkout, config or Git fsck before
excluding those clone directories from the snapshot. For successful
pushes, cases inspect refs and fsck before excluding the bare object
stores, where Git unpacks small transfers and ZiGit retains packs.

## Open differences

* Local transport only. Shallow recommendations are parsed but the
  transport has no depth negotiation. Partial clone, alternates,
  parallel jobs, forced progress, multi-remote fetch, dry-run fetch and
  the associated traces are outside this implementation. No HTTP or
  SSH backend is needed for the selected scripts.
* On-demand fetch checks the updated tips for missing objects at current
  indexed paths. Rename history, intermediate commits, absent mappings
  and FETCH_HEAD-only updates can be missed. Update also treats a
  dangling local object as available. For example, record a second
  child commit in the parent, then reset the child's only branch to
  `HEAD^` and run `submodule update --merge`. Git may attempt another
  fetch when ZiGit uses the local object.
* Recursive checkout covers existing active checkouts. Removal and
  introduction of links across branches, failures after earlier children
  moved, complex pathspecs, and sparse combinations need more work.
  The direct linked-worktree differential case and t7412 cover private
  module storage. The separate F11 t2405 skips remain in place.
* Direct single-path rm/mv only. Moving a parent directory, multiple
  operands, unusual gitfile destinations and nested relocation through
  mv need additional cases. Recursive grep uses current active mappings
  even for old revisions. Renamed or absent historical bindings can differ.
* Recursive push handles current indexed paths and ordinary branch
  refspecs. Missing child stores and children without remote-tracking
  refs are skipped. It does not follow historical renames, recurse
  further during child push or implement `only`. Complex refspecs,
  mixed deletion and creation, and divergent remote names need more
  work. Child refs can advance even if a later parent update fails.
* Remaining differences include unusual name validation, custom local
  updates, some error and retry diagnostics, seven-digit summary
  abbreviations, inline diff prefixes and summary filtering. Receive-side
  fsck of historical `.gitmodules` blobs is separate from the command
  parser. The skip manifest identifies the affected tests individually.

## Verification

The negative control was built with `nice zig build -j1` from
`git archive 4769e8e` extracted into `.zig-cache/before`. All 67 distinct
`sub-` cases failed there and passed on the worker. The names of the
failures across the filtered baseline runs were sorted and compared
against the successful names in the full differential log. The sets
matched exactly.

The upstream harness routes submodule, submodule--helper and clone in
the t74 scripts, plus add in t7414. It routes status/diff in t7506,
diff/diff-files/diff-index in t4027 and fetch in t5526. The test-tool
wrapper maps the submodule config and active predicates to the ZiGit
helpers. Git supplies unrelated fixture and inspection commands. The
scripts are unmodified. [skips.txt](../../tests/upstream/skips.txt)
records one reason per skip including fixture dependencies. The MINGW
prerequisite in t7417 is conditional.

```text
t7400-submodule-basic: 117 passed, 0 failed, 3 skipped
t7401-submodule-summary: 23 passed, 0 failed, 0 skipped
t7403-submodule-sync: 18 passed, 0 failed, 0 skipped
t7406-submodule-update: 52 passed, 0 failed, 15 skipped
t7407-submodule-foreach: 22 passed, 0 failed, 1 skipped
t7411-submodule-config: 20 passed, 0 failed, 0 skipped
t7412-submodule-absorbgitdirs: 12 passed, 0 failed, 0 skipped
t7413-submodule-is-active: 9 passed, 0 failed, 0 skipped
t7414-submodule-mistakes: 5 passed, 0 failed, 0 skipped
t7416-submodule-dash-url: 6 passed, 0 failed, 12 skipped
t7417-submodule-path-url: 3 passed, 0 failed, 2 skipped
t7419-submodule-set-branch: 9 passed, 0 failed, 0 skipped
t7506-status-submodule: 40 passed, 0 failed, 0 skipped
t4027-diff-submodule: 20 passed, 0 failed, 0 skipped
t5526-fetch-submodules: 33 passed, 0 failed, 21 skipped
F12 sub: 15 scripts: 389 passed, 0 failed, 54 skipped
```

All gates ran serially with `nice zig build -j1`. The unit run used
`--summary all`. The upstream runner prints one line per script, so
the last line below is followed by a separate tally of the full log.

```text
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
+- run test 23 pass (23 total) 1s MaxRSS:6M
   +- compile test Debug native success 430ms MaxRSS:163M
pass=1423 fail=0 known=4
faults: pass=367 fail=0
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
```

```text
All TAP suites: 217 scripts: 10305 passed, 0 failed, 2454 skipped
Whole scripts skipped: 1
```

The whole-script skip is t0034, which requires explicit sudo opt-in. The
four known differential cases are the pre-existing corrupt-object reads.
