# F3 worktree

Tested on Linux with Zig 0.16.0 and Git 2.43.0. The local v2.43.0
references were `Documentation/gitignore.txt`, `git-check-ignore.txt`,
`git-add.txt`, `git-rm.txt` and `git-status.txt`. The implementation uses
ZiGit libraries throughout. Only tests run Git.

The sandbox mounted the clone's Git metadata read-only. Commits on
`swarm/f3-worktree` use a copy made with `cp -a .git .zig-cache/git` at
`d2efc6c`. The bundle is `.zig-cache/worktree.bundle`. Use
`GIT_DIR=.zig-cache/git git log --oneline d2efc6c..` to inspect the commits.
The working files are also present in the clone.

## Scope

* [ignore.zig](../../src/ignore.zig) caches rules by directory. It reads
  `core.excludesFile` or the XDG/home default, `.git/info/exclude`, then
  per-directory `.gitignore` files. Deeper rules and later lines have
  precedence. An excluded directory blocks re-inclusion of descendants.
  Supports negation, leading and trailing slash, escapes, trailing spaces,
  BOM, CRLF, `*`, `?`, `**`, ranges, ASCII character classes and
  `core.ignoreCase`. In-tree symlinked ignore files are skipped with a warning.
* [cmd_worktree.zig](../../src/cmd_worktree.zig) implements `check-ignore`
  with `-v`, `-n`, `-q`, `--stdin`, `-z` and `--no-index`. The stdin
  protocol accepts quoted lines or NUL records and flushes per input path.
* `add` stages literal files, directory prefixes and `.`. Supports
  `-A/--all`, `-u/--update`, `-f/--force`, `-n/--dry-run`, `-v/--verbose`,
  `--ignore-errors`, `--chmod=+x/-x`, `-N/--intent-to-add`, `--refresh`,
  `--ignore-removal` and dry-run `--ignore-missing`. Tracked edits and
  deletions precede new paths. Directly naming an ignored path reports the
  excluded ancestor or file while other valid paths can still be staged.
  Uses the existing file mode and symlink handling, including emulated
  symlinks. Partial staging on read errors requires ignore-errors.
* `rm` supports `--cached`, `-r`, `-f`, `-n`, `-q`, `--ignore-unmatch` and
  long forms of force, dry-run and quiet. It checks all selected paths
  before deletion, groups the safety diagnostics, and removes empty
  parent directories. Each parent is opened without following symlinks.
* [worktree.zig](../../src/worktree.zig) supplies traversal, literal
  selection, HEAD loading and stat comparisons. [status.zig](../../src/status.zig)
  compares sorted HEAD and index entries, then checks working files. It
  handles ordinary and unmerged stages, intent entries, type changes,
  untracked directory grouping, ignored files, unborn and detached HEAD,
  branch tracking and ordinary merge hints. Formats include long,
  `-s/--short`, `--porcelain[=v1|v2]`, `-b/--branch`, `-z`,
  `-u/--untracked-files[=no|normal|all]`, `--ignored[=no|traditional|matching]`,
  `--[no-]ahead-behind` and `--[no-]show-stash`.
* The stat fast path compares mode, size, timestamps, inode and ownership.
  Matching entries older than the index avoid blob reads. Entries in the
  same second as the index or newer receive content checks. Rewriting
  the index marks a still-racy same-size modification with size zero so
  future checks cannot reuse its stale stat match. A clean refresh leaves
  the tree cache valid. Status acquires an optional exclusive lock before
  reading the snapshot and skips publication on contention or
  `GIT_OPTIONAL_LOCKS=0`. Add and rm require the lock. All three use the
  existing index encoder and lock/rename writer, including alternate indexes.

## Shared files

* `src/main.zig` adds dispatch only.
* `src/cmd_config.zig` exposes an arena-backed collection of the existing
  ordered config sources for `Config.get`, including global settings,
  includes and environment pairs.
* `src/cmd_index.zig` exports the existing state, stat, content, quoting,
  installation and tree helpers. A small `ls-files --error-unmatch` hook
  uses literal verification from worktree.zig for upstream add/rm checks.
  `read-tree` uses the existing refs resolver so `read-tree HEAD` works in
  the upstream refresh fixture.
* No changes to the index codec, object store, tree, commit, refs or config
  parser. No changes to init, log or commit commands.

## Differential evidence

[worktree.sh](../../tests/cases.d/worktree.sh) contains 102 exact cases.
The 16 ignore checks cover precedence, globbing, escaped patterns,
streaming, tracked paths, errors and quoting. The 33 add cases cover
selection, modes, intent, bytewise comparison with a Git index built in
the same directory, partial failure, contention and SHA-256. The 21 rm
cases check file presence, pruning, grouped safety refusals, the index
and symlink boundaries. The 30 status cases cover the formats, config,
conflicts, detached HEAD, tracking, refresh and races. One case each
checks the ls-files and read-tree integrations.

The baseline came from `git archive d2efc6c` extracted into
`.zig-cache/before` and built there. The same current tests ran with
`bash tests/diff.sh BINARY '^worktree\.'`. Ordered baseline then final
results follow.

```text
pass=0 fail=102 known=0
pass=102 fail=0 known=0
```

### Differences found and corrected

Start each row in a fresh `git init -q` repository with a configured test
identity. G is the absolute executable path. The baseline rejected all
four commands. The named cases contain the complete fixtures.

| Minimal reproduction | Git behavior matched |
| --- | --- |
| `printf "*\n!ok\n" >.gitignore && "$G" check-ignore -v ok` | Verbose mode reports the negation and succeeds. The normal check is silent and exits 1. |
| `echo one >.gitignore` then send `one` to `"$G" check-ignore -vn --stdin` with the pipe still open | The response is available before EOF. The initial buffered reader stalled. See ignore-stream. |
| `cd .git && "$G" check-ignore foo` | Rejects execution within the metadata directory with exit 128. |
| `echo "a[[:digit:]]" >.gitignore && "$G" check-ignore -v a1` | Recognizes the inner class without ending the bracket expression early. |
| `mkdir d && touch d/f a && echo d/ >.gitignore && "$G" add d/f a` | Names d in the ignored-file error, stages a and exits 1. |
| `git config add.ignore-errors true && touch a b && chmod 000 a && "$G" add .` | With ordinary user permissions, honors the hyphenated key and stages b after the read failure. |
| Seed stages 1 and 2 at modes 100644 and 100755 as in add-conflict-stage, then `git config core.filemode false && "$G" add file` | Uses stage 2 for the resolved executable bit. |
| `touch "a*" ab && "$G" add ":(literal)a*"` | Selects the literal filename. The rm-literal test also checks colon-prefixed names. |
| `touch a && git add a && mkdir other && mv a other/a && mkdir a && touch a/child && "$G" rm a` | Fails with “Is a directory” and keeps the index entry. |
| `mkdir d e && touch d/f e/f && git add d && rm d/f && rmdir d && ln -s e d && "$G" rm d/f` | Refuses the staged/local mismatch and leaves e/f alone. |
| `touch a && git add a && git commit -qm base && touch -d @1000000000 .git/index && "$G" status -uno` | Refreshes the racy index even though content is clean. |
| With `core.trustctime=false`, stage “one”, replace it with “two”, restore the exact mtime and set the index mtime later in that second | Reports the change twice and zeroes cached size. See status-racy-dirty for the exact times. |
| `git commit --allow-empty -qm base && git branch up && git branch --set-upstream-to=up && git commit --allow-empty -qm ahead && "$G" status -sb` | Reports the tracking name and ahead count. |
| Create conflicting edits on two branches as in status-unmerged, merge and run `"$G" status` | Shows merge-specific advice and omits the ordinary unstage hint. |
| `touch a && git add a && "$G" ls-files --error-unmatch a missing` | Prints a, diagnoses missing, exits 1. |
| `touch a && git add a && git commit -qm base && "$G" read-tree HEAD` | Resolves HEAD through refs before unpacking. |

## Gate results

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
test success
+- run test 19 pass (19 total) 1s MaxRSS:6M
   +- compile test Debug native success 1s MaxRSS:150M
```

`zig build diff`

```text
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=448 fail=0 known=4
```

`zig build faults`

```text
faults: pass=31 fail=0
```

The four known differences belong to the existing object corruption
cases. The fault gate used the Linux seccomp injector from
[the F2 config report](../f2/config.md) via
`ZIGIT_FAULT_INJECTOR="$PWD/.zig-cache/deny.py"`. No ptrace access is
needed for that run. The fault gate's existing totals exclude the
additional checks below.

For a separate transaction probe, initialize a fresh repository per
command and failure, stage a file containing “old” with Git, prewrite
the “new” blob with Git, and copy the index. For add, replace the file
with “new”. For status, change only its mtime. Invoke the injector with
the syscall selector below followed by the absolute zigit binary and
`add file`, `rm --cached file` or `status -uno`. Each failure preserved
the complete prior index, left no index.lock, and permitted a successful
retry with a changed index readable by Git.

```text
add write,writev,pwrite64,pwritev:error=ENOSPC exit=128 unchanged, no lock, retry OK
add rename,renameat,renameat2:error=EIO exit=128 unchanged, no lock, retry OK
rm write,writev,pwrite64,pwritev:error=ENOSPC exit=128 unchanged, no lock, retry OK
rm rename,renameat,renameat2:error=EIO exit=128 unchanged, no lock, retry OK
status write,writev,pwrite64,pwritev:error=ENOSPC exit=0 unchanged, no lock, retry OK
status rename,renameat,renameat2:error=EIO exit=0 unchanged, no lock, retry OK
```

### Upstream coverage

[run.sh](../../tests/upstream/run.sh) runs the unmodified Git 2.43.0
scripts. The summary counts include setup and cleanup. Previous suites
retain their Git porcelain fixtures, including index.skipHash and
gitlinks. In t0008, built Git initializes the empty template and stages
the fixtures including the embedded repository. ZiGit handles
check-ignore and status there. The other new suites dispatch the four
worktree commands to ZiGit. Single `-c key=value` overrides for status,
rm and check-ignore and `--no-optional-locks status` use the corresponding
environment variables in the wrapper. Built Git supplies operations such
as commit, branch, checkout, merge, stash and diff. This measures only
the worker's command surface.

Every skip has an individual reason in
[skips.txt](../../tests/upstream/skips.txt). These include test-lib
prerequisites, unsupported modes, setup dependencies and assertions
that would otherwise only exercise built Git. In particular, t7508.16
and .17 expect a file produced by the skipped verbose diff tests.
t3600.73 is an upstream expected failure for a replaced parent symlink.
ZiGit refuses the unsafe traversal. Test-lib counted this as a fixed
test in the exploratory run, outside its success and failure counters.

`zig build upstream`

```text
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
t0008-ignores: 393 passed, 0 failed, 3 skipped
t3700-add: 48 passed, 0 failed, 7 skipped
t3600-rm: 50 passed, 0 failed, 32 skipped
t7060-wtstatus: 14 passed, 0 failed, 3 skipped
t7064-wtstatus-pv2: 18 passed, 0 failed, 10 skipped
t7061-wtstatus-ignore: 24 passed, 0 failed, 1 skipped
t7508-status: 57 passed, 0 failed, 64 skipped
```

The seven new scripts total **604 passed, 0 failed, 120 skipped**.
The full runner totals **1223 passed, 0 failed, 396 skipped**.

## Open differences

* Rename and copy detection are out of scope. After `git mv a b`,
  expect independent deletion and addition records. No submodule
  staging, recursive removal, .gitmodules rewriting or status summaries.
  A nested repository is a traversal boundary. Adding it reports an
  unsupported embedded repository, including when its HEAD is unborn.
* Literal path and prefix selection only. General glob, exclusion,
  attribute and case-insensitive pathspecs are unsupported. For example
  `status -- 'dir/i*'` misses the glob expansion. Ignore-file patterns
  use separate glob matching. No locale-sensitive matching or complete
  malformed pattern compatibility. Stdin check-ignore records have a
  64 KiB reader limit and the command arena grows with the input.
* No interactive/patch add, pathspec files, CRLF or attribute filters,
  sparse checkout management, split index, index.skipHash writes, or
  batch fsync. `ls-files -X` is still unsupported. The new literal
  verification does not implement general ls-files pathspec semantics.
* No status diff output, columns, colors, comment prefixes, slow-scan
  advice, fsmonitor, untracked cache, or exhaustive rebase and sequencer
  state. Detached descriptions depend on the checkout reflog. Tracking
  assumes standard local branches or remote-tracking names. Custom
  refspecs and shallow or packed histories need more object and ref work.
* Inherits Linux statx, loose object and linked-worktree limitations.
  The command arena holds the index, HEAD tree, scanned names and
  any traversed history. Unusual permission and invalid option messages
  may differ. Usage is abbreviated. Atomic publication covers the index
  only. A failed add may leave complete blobs. A late rm failure cannot
  restore worktree files already unlinked. No crash durability claim.
