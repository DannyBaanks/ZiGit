# F3 commit worker

Zig 0.16.0 on Linux, Git 2.43.0 as the test oracle. The local v2.43.0
Documentation files for init, commit, log, pretty formats and revision lists
define the command model. ZiGit reads and writes the repository directly.
The sandbox marks .git read-only. Commits are on swarm/f3-commit in
`.zig-cache/git`, copied once from the clone at d2efc6c. The transfer file
is `.zig-cache/commit.bundle`. The original checkout metadata stays at the
base. The working files are present in this clone.

## Scope and evidence

[The differential cases](../../tests/cases.d/commit.sh) use exact mode.
Their scripts also expose commit objects, refs, reflogs, Git's own reading of
the index and gitfiles where the shared snapshot compares only filenames.
Each case runs in a separate directory with the Git oracle and with ZiGit.
Fixture creation and verification can use Git. The executable has no Git
backend.

| Cases | Behavior |
| --- | --- |
| 14 f3.init | init.defaultBranch, initial branch options including attached -b, quiet, advice, re-init and ignored branch warnings, invalid names, bare and explicit GIT_DIR, GIT_WORK_TREE, separate gitdir creation, reuse and relocation, symlinked .git, GIT_DEFAULT_HASH and the test harness branch override. Existing F1 hash format and description behavior retained. |
| 46 f3.commit | Index to tree to commit, SHA-1 and SHA-256, -q, -m paragraphs, -F file and stdin, --allow-empty, --allow-empty-message, -a/--all for tracked content, modes, links and deletions, alternate index, --amend with -m or --no-edit, root and merge parents, --author including pattern lookup, --date, strip/whitespace/verbatim, signoff, --no-verify, empty message and editor failure, identity and option errors, clean and dirty worktrees, locks, conflicts and same-size changes. |
| 33 f3.log | Committer time with stable ties, --topo-order, --date-order, --reverse, -n, -N, --max-count, --skip, A..B with omitted endpoints, ^A, --all, --first-parent, --merges and --no-merges. Default medium, oneline, short, full, fuller, raw, --oneline, --abbrev-commit, --abbrev, short decoration, --pretty, --format, aliases, custom separators and a Latin-1 message fixture. |
| 3 f3.rev-list | Shared walker, IDs, --all, --count, limits, reverse, exclusions, ranges, --header, --no-commit-header and custom formats. |

Commit identities use GIT_AUTHOR_* and GIT_COMMITTER_* before role-specific
config and user.name/user.email. The error paths cover user.useConfigOnly,
an empty name, and missing email on this host. Raw timestamps, @ timestamps
and ISO calendar dates with offsets are supported. Amend reuses the original
author and date unless overridden. HEAD is updated with the expected old ID
through refs.Transaction. The action in the reflog is commit (initial),
commit or commit (amend). For a detached HEAD the branch stays unchanged.
Commit reports the branch, root marker, abbreviated ID, subject, different
author and explicit or inherited author date. The staged-summary case compares
only the first two output lines and verifies the tree separately.

Log supports %H %h %T %t %P %p %s %b %B %n %% %xNN %d %D %e and the
a/c identity fields n, e, l, d, D, r, t, i, I and s. Date modes are default,
iso, iso-strict, rfc, short, raw, unix and relative. The relative test uses
fixed old timestamps and the system clock for both commands. The walker
marks excluded ancestry first. The normal walk queues parents by time as
commits are emitted. Date and topo order count reachable children first and
release a parent after its last child. Filters and limits apply before reversal.

## Integration and writes

- Only dispatch changes in main.zig. The earlier local init routine remains
  unused there. cmd_init.zig owns initialization. repo.readGitfile and
  config_edit.assignment gained public visibility.
- cmd_config.zig exposes combined reads through the existing scope, include
  and environment machinery, and a single-file setter using the config
  editor for symlink relocation. The resulting invocation-arena entries
  support Config.get. Init omits any enclosing repository's local scope.
- cmd_index.zig only exposes State, initialVersion, stat, changed, lockFailed,
  processPath, others and writeTree. The commit command uses the existing
  index codec and stat, content, tree, and path processing. No new add, rm,
  status or ignore implementation. No changes to refs, objects, tree, commit
  or index library internals.
- Index, gitfile, new init files and COMMIT_EDITMSG use exclusive sibling
  locks followed by rename. A failed writer unwinds its own locks. For -a
  the new index bytes are staged before ref preparation and renamed after
  ref publication. An aborted -a preserves the old index. The normal path
  can publish a refreshed cache tree before an eventual rejected commit.
  Git also leaves complete loose objects and COMMIT_EDITMSG on several
  failure paths. Existing files-backend limits apply. There is no rollback
  journal across ref, reflog and index renames, or across all init files.
  A late failure can leave earlier complete publications or directories.

## Divergences corrected

Start with the differential harness environment and a fresh repository for
commit and log examples. G denotes the binary under test. The base lacks
both porcelain commands and rev-list. These reproductions also cover
differences detected while developing the new paths.

| Reproduction | Verified behavior |
| --- | --- |
| `GIT_CONFIG_GLOBAL=/dev/null $G init r` and `$G init -qbmain s` | Advice only for an unconfigured default, with the exact blank hint lines. |
| `GIT_DIR=repo.git $G init` then repeat with `-b ignored` | Bare config and the re-init warning. GIT_WORK_TREE changes bare inference. |
| `git init -q w && mv w/.git w/here && ln -s here w/.git && $G init --separate-git-dir=store w` | Preserve the symlink, replace its target by a gitfile and record core.worktree. |
| `git init -q --separate-git-dir=store.git w && $G init -b ignored --separate-git-dir=store.git second` | An existing destination counts as re-init. Keep its branch. |
| `git config user.useConfigOnly true && unset GIT_COMMITTER_EMAIL && $G commit --allow-empty -m msg` | Write COMMIT_EDITMSG before reporting missing committer email. Missing author fails earlier. |
| `$G commit --allow-empty -m "Signed-off-by: hula"` | Reject a signoff-only message after whitespace cleanup. |
| `printf "# drop\nsubject\n" \| $G commit -F - --cleanup=strip --allow-empty` | The editable message retains the comment. The commit object omits it. |
| `git commit -qm base --allow-empty && git checkout -q --detach && $G commit -m x` | Use the checkout reflog for detached-at and detached-from diagnostics. |
| `o=$(echo a \| git hash-object -w --stdin) && printf "100644 %s 2\ta\n" "$o" \| git update-index --index-info && $G commit -m x` | Print the unmerged path on stdout as well as the fatal error on stderr. |
| `git config core.trustctime false && git config core.checkStat minimal && echo one >a && git add a && touch -r a .git/index && echo two >a && touch -r .git/index a && $G commit -qm x && git status --short` | Preserve a same-size unstaged edit when index and file mtimes coincide. An intermediate build hid the modification after rewriting the index. |
| `$G log --pretty=format:%h -2` versus `$G rev-list --pretty=format:%h -2 HEAD` | Log separates records. Rev-list emits commit headers and terminates nonempty records. |
| `git config i18n.commitEncoding ISO8859-1 && printf "caf\351\n" \| git commit -q --allow-empty -F - && git config --unset i18n.commitEncoding && $G log --format="%e %s"` | Expose the original encoding and render the message in UTF-8. |

## Reproduction and results

All temporary files and compiler caches live under the clone's .zig-cache.
The control was extracted with git archive d2efc6c into .zig-cache/before
and built there. With TMPDIR and ZIG_GLOBAL_CACHE_DIR set to absolute paths
under .zig-cache, the following selection gave the two summaries below.

```sh
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^f3\.'
bash tests/diff.sh zig-out/bin/zigit '^f3\.'
```

```text
pass=0 fail=96 known=0
pass=96 fail=0 known=0
```

Final gates used zig build test --summary all, zig build diff, zig build faults
with the [F2 seccomp injector](../f2/config.md) in ZIGIT_FAULT_INJECTOR,
and zig build upstream.

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
test success
+- run test 19 pass (19 total) 1s MaxRSS:6M
   +- compile test Debug native success 422ms MaxRSS:147M

git: git version 2.43.0  zigit: zigit version 0.0.1
pass=442 fail=0 known=4
faults: pass=31 fail=0
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
t1300-config: 161 passed, 0 failed, 58 skipped
t1400-update-ref: 190 passed, 0 failed, 1 skipped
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
t0001-init: 34 passed, 0 failed, 27 skipped
t7501-commit-basic-functionality: 26 passed, 0 failed, 43 skipped
t7502-commit-porcelain: 17 passed, 0 failed, 62 skipped
t4202-log: 9 passed, 0 failed, 137 skipped
t4205-log-pretty-formats: 16 passed, 0 failed, 108 skipped
t6000-rev-list-misc: 3 passed, 0 failed, 15 skipped
t6006-rev-list-format: 33 passed, 0 failed, 47 skipped
```

Total upstream 757 passed, 0 failed, 715 skipped. The added suites
contributed 138 passed, 0 failed, 439 skipped. The four known differential
cases predate this work. Upstream counts include fixtures. See the
[manifest](../../tests/upstream/skips.txt) for individual reasons.
The wrapper routes init directly, commit in t7501/t7502, log in t4202/t4205
and t6000/t6006, and rev-list in t6000/t6006 to ZiGit. Other commands use
the original F2 routing. In particular built Git creates commit fixtures for
the log tests and handles log verification in the commit tests. Leading -C
is handled by the wrapper. Leading -c, aliases and other global switches
can use built Git. Tests requiring those features as the assertion were
excluded. The F2 runner's injected -b was removed.

In a separate probe, start with a committed file f and change it. Run
`$deny write,writev,pwrite64,pwritev:error=ENOSPC "$G" commit -aqm change`
or `$deny rename,renameat,renameat2:error=EIO "$G" commit -aqm change`
in fresh repositories. Both exited 128. SHA-256 sums of HEAD, index,
COMMIT_EDITMSG, the branch and both reflogs were unchanged, no .lock
remained, and retry followed by git fsck --strict and git show HEAD:f
succeeded. Later rename failures remain untested by this probe.

## Boundaries

- No GPL template text added. The existing description is retained.
  info/exclude and hooks/*.sample are omitted. Custom templates, --shared,
  linked worktrees, alternate object directories, cross-device relocation
  and full diagnostics for bad paths or incomplete repositories remain open.
- The files-changed diffstat and create/delete/mode lines need diff work
  in F4. No editor is launched. Missing input takes the false-editor error
  path, except for --no-edit and earlier validation failures. COMMIT_EDITMSG
  lacks Git's editor instructions and status template. --no-verify is
  accepted. No hooks are run, even without that option. No GPG signing,
  partial commits, interactive staging, finishing pending merges, full
  trailer engine, approximate date parser or automatic local timezone
  detection. Missing dates use the clock with UTC offset. Automatic identity
  is a Linux passwd and hostname approximation. Nothing-to-commit output
  for ignored files, grouped directories, unusual quoting, submodules and
  upstream tracking can differ. Filters and ignore handling belong elsewhere.
- F4 covers pathspecs and patch/stat output. Loose objects only. No graphs,
  symmetric difference, reflog walks, grep, --objects, bisect, colors,
  mailmap, signature, source, trailer, describe, alignment or wrapping
  placeholders, email/reference formats or general encoding conversion.
  Unknown placeholders generally remain literal. Custom format -z is
  covered. Built-in layout variants, malformed records, unusual options
  and arbitrary configuration combinations lack exhaustive parity.
  The walk keeps visited commit payloads in the arena, and topological
  ordering scans reachable history before applying the count limit.
