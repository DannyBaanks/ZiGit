# F13 history rewriting and tools

This work starts at `85d05931` on `swarm/f13-tools`. The sandbox mounts the
clone's Git metadata read-only. Commits use `GIT_DIR=.zig-cache/git` with
the same worktree and a local worker identity. The handoff is
`.zig-cache/tools.bundle`. No push.

## Commands

* `filter-branch` handles `--env-filter`, `--tree-filter`, `--index-filter`,
  `--parent-filter`, `--msg-filter`, `--commit-filter`, `--tag-name-filter`,
  `--subdirectory-filter`, `--prune-empty`, `--original`, `-d`, `-f` and
  `--force`. It defaults to HEAD, `.git-rewrite` and `refs/original/`.
  The revision set and walker traverse ordinary refs, ranges and selectors
  such as `-- --all` or `-- --branches` in parent-before-child order.
  A path-limited walk remaps skipped commits to their selected ancestor.
  The map can store zero, one or several replacement parents per commit.
  The commit builder preserves raw messages including missing final LF.
  Tag reconstruction retains the tagger and message and removes PGP signatures.
* User filters run under `sh -c`. A private PATH entry resolves ordinary
  `git` calls inside filters to this same ZiGit executable. The helpers
  `map`, `skip_commit` and `git_commit_non_empty_tree` are available.
  Read-tree, checkout-index, add and write-tree operate on a private index
  and worktree. The filter strings are trusted shell code, with the caller's
  filesystem access. Arbitrary side effects in them are outside rollback.
* `quiltimport` reads the series in order with blank lines, comments and
  `-pN` strip counts. Supports `--patches`, `--series`, `QUILT_PATCHES`,
  `QUILT_SERIES`, `--author`, `-n` / `--dry-run` and `--keep-non-patch`.
  Mail headers supply the identity and date. A missing subject falls back
  to the patch basename without its .patch suffix. A missing author can
  be supplied on stdin. Each patch uses the existing mail and apply code.
* `bugreport` supports `-o`, `-s`, their long forms, `--[no-]diagnose`
  and `--diagnose=stats|all`. It writes the template, system information
  and enabled hook names and honors an explicit editor. `diagnose` uses
  the same output and suffix options and `--mode=stats|all`. The ZIP
  writer stores diagnostics.log, packs-local.txt and objects-local.txt.
  All mode adds regular files at the root of .git and in hooks, info,
  logs and objects/info. It can include sensitive config and reflogs.
* `sh-i18n--envsubst` implements variable listing and expansion restricted
  to names present in the supplied format. Shell expressions stay literal.
* `imap-send` handles the local preauthenticated `imap.tunnel` case,
  `imap.folder`, quiet mode, `--no-curl`, mailbox splitting, EXAMINE,
  APPEND with CRLF and LOGOUT. No sockets or login. Tests use a local
  pipe fixture. The installed Git 2.43.0 rejects `--to` with status 129
  and empty stdout. It warns about `--no-curl` even with a tunnel.
* The baseline already dispatches `unpack-file`, `pack-redundant`,
  `for-each-repo`, `init-db`, `fsck-objects` and `stage`. F12 already
  routes t5323 and t0068.

## Integration and failure handling

New command dispatch is in src/cmd_tools.zig. Outside the tools modules
the only Zig changes are a dispatch entry in main.zig and making
patch_am.authorDate public for the existing RFC mail date conversion.

The rewrite prepares changed refs, expected old IDs, backup refs, updates
to tags and removal of stale backups in one batch. The existing merge
batch stages affected files and the index and calls refs.Transaction
with atomic rollback. Worktree and index changes are checked again before
publication. On a failed patch, earlier quilt commits stay committed.
Complete unreachable objects may remain. The transaction protects against
reported write failures. It provides no power loss or concurrent reader
snapshot guarantee.

The tools probes in tests/faults.sh number calls by process and syscall.
They inject ENOSPC on staging writes and EIO on publication renames,
check original refs and logs, verify the quilt index and worktree, check
for leftover locks and scratch data and retry followed by strict fsck.
The rewrite fixture prunes a shared empty tip on two bare branches.
The quilt fixture updates one tracked file. Object data writes have their
own fallback and are tested by the existing object probes. Ptrace was
denied here, so the runs used tests/refsfaults_inject.py.

## Differential evidence

The oracle is system Git 2.43.0 on Linux. Negative controls used a
separate `git archive 85d05931` build in .zig-cache/before. The following
groups in tests/cases.d/tools.sh all failed on that binary.

| Group | Baseline output | What is compared |
| --- | --- | --- |
| filter | `pass=0 fail=10 known=0` | Identities, messages, mapped parents, skip, tree rename, private index, prune, subdirectory, tags, backups, force, dirty state and filter failure |
| quilt | `pass=0 fail=5 known=0` | Two dated mails, author fallback, custom series, dry run and errors |
| report, diagnose, env | `pass=0 fail=8 known=0` | Hook list, template, duplicate refusal, archive inventory, counts, mode, variable grammar and errors |
| imap | `pass=0 fail=4 known=0` | Unknown option, missing folder, empty mail and complete local tunnel transcript including literal bytes |

Git's quilt shell script expands a temporary path without quoting it.
For a clone path containing spaces the oracle fixture uses
`GIT_DIR=/proc/$BASHPID/cwd/.git` so it reaches the import. The dated
fixtures let us compare exact object IDs and raw commits.

### Corrections found by comparison

* Check out an orphan branch after tracking a submodule, commit an empty
  tree, branch to-delete, then run `filter-branch -f --prune-empty to-delete`
  (t7003.46). The cached diff check falsely reported staged changes.
  Comparing the decoded index with HEAD fixes the clean check.
* Run `filter-branch -f --index-filter "git rm --ignore-unmatch --cached to-drop.t" rewrite`
  with the upstream test environment (t7003.47). The warning must also
  be suppressed when Git's abbreviated option test setting is present.
* Commit a new file to-exclude.t after a normal commit, branch ancestor,
  then `filter-branch -f ancestor -- :^to-exclude.t` (t7003.48). Treating
  the exclusion as a literal path left no history. Comparing the other
  paths maps the tip to the preceding commit.
* In a fresh repository run `GIT_EDITOR=: git bugreport --diagnose=all -s test`.
  Missing logs generate a warning while the rest of the archive succeeds.

## Limits

* No incremental state branch, setup shell or full rev-list option and
  pathspec languages. Filters use separate shells. Exported environment
  changes pass from the env filter into subsequent filters, shell-local
  functions and variables do not persist between steps. Progress timing
  and the unsuppressed warning differ from Git. Existing user directories
  are preserved under force by nesting a private scratch directory. Paths
  containing a colon cannot be used for the private PATH entry.
* Large histories can retain parsed commits, environments and maps for
  the command lifetime. Unusual encodings, grafts, complex path-limited
  merges, file/directory exchanges and recursive submodule checkouts
  are outside the parity claim.
* Quilt import inherits the patch parser and application limits. No
  resume protocol or full interactive author retry loop. Invalid input
  and recovery diagnostics may differ.
* Reports expose the actual Zig build and use a subset of strftime
  conversions. Disk space probing uses Linux 64-bit statfs. Alternate
  object stores, all linked worktree layouts and byte-identical ZIP
  compression are outside coverage. There is no implicit editor launch
  when no editor is specified.
* No direct IMAP networking, authentication, TLS or automatic mailbox
  creation. A configured tunnel is a user command. `instaweb` and
  `web--browse` need server lifecycle, Gitweb installation or browser
  selection and launch logic, so they were deferred. t9001 exercises
  Perl send-email and was excluded. The local v2.43.0 tree has no shell
  test referencing quiltimport.

## Upstream routing

The runner sends filter-branch, bugreport, diagnose and the envsubst
calls from gettext fallbacks to ZiGit. t3040 routes fsck and the diff
family. Git builds fixtures and supplies independent assertions.
With the same skips, the 85d05931 binary reported
`t7003-filter-branch: 9 passed, 36 failed, 3 skipped`, including failures
of tests 46 through 48. The added scripts on the new binary reported the
following results.

```text
t7003-filter-branch: 45 passed, 0 failed, 3 skipped
t0091-bugreport: 13 passed, 0 failed, 0 skipped
t0092-diagnose: 4 passed, 0 failed, 0 skipped
t0201-gettext-fallbacks: 8 passed, 0 failed, 0 skipped
t3040-subprojects-basic: 11 passed, 0 failed, 0 skipped
81 passed, 0 failed, 3 skipped
```

Both t7003.13 and .14 require state-branch persistence. The optional
.30 skip covers the GPG prerequisite on this host. F12's t5323 still
reports `t5323-pack-redundant: 17 passed, 0 failed, 0 skipped`.

## Verification

Zig 0.16.0, serial `nice zig build <step> -j1 --summary all`, with
TMPDIR under .zig-cache and ZIG_GLOBAL_CACHE_DIR under .zig-cache/global.
The faults step used `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"`.

```text
$ nice zig build test -j1 --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
$ nice zig build diff -j1 --summary all
pass=1560 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
$ nice zig build faults -j1 --summary all
faults: pass=464 fail=0
Build Summary: 3/3 steps succeeded
faults success
$ nice zig build upstream -j1 --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
```

Summing the upstream TAP counters gave 236 scripts with 10914 passed,
0 failed and 2422 skipped. Seven additional scripts were omitted in full.
The baseline runner skips credential-cache (t0301). Loopback sockets were
unavailable for t5570, t5700, t5702 and t5811. Apache was unavailable for
t5812 and t0034 requires explicit sudo opt-in. The differential harness
also skipped its TCP loopback checks. No transport files changed.
The four known differences are the pre-existing loose object size,
trailing content, trailing zlib bytes and hash mismatch checks.

## Object reader fuzzing

After rebuilding with `nice zig build -j1`, ran
`nice python3 tests/fuzz_git.py zig-out/bin/zigit 10000 <seed>`
serially with the following results.

```text
fuzz_git seed=20261217 inputs=10000 checks=30000 same=27213 stricter=2787 bugs=0
  stricter (bytes after the zlib stream): 276
  stricter (content does not match its name): 972
  stricter (payload length differs from header): 1539
fuzz_git seed=20261218 inputs=10000 checks=30000 same=27282 stricter=2718 bugs=0
  stricter (bytes after the zlib stream): 296
  stricter (content does not match its name): 914
  stricter (payload length differs from header): 1508
fuzz_git seed=20261219 inputs=10000 checks=30000 same=27257 stricter=2743 bugs=0
  stricter (bytes after the zlib stream): 328
  stricter (content does not match its name): 934
  stricter (payload length differs from header): 1481
```

Total `inputs=30000 checks=90000 same=81752 stricter=8248 bugs=0`.
All stricter results were in documented classes. This fuzzer mutates
loose objects and exercises cat-file. It does not exercise filter scripts.
