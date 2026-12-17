# F3 refs writer failures and linked worktrees

Tested on Linux with Zig 0.16.0 and Git 2.43.0. The starting revision was
`d2efc6c`. The checkout's Git metadata was read-only. Commits on
`swarm/f3-refsfaults` use `GIT_DIR=.zig-cache/git` and the transfer file
is `.zig-cache/refsfaults.bundle`.

## Writer checks

[tests/faults.sh](../../tests/faults.sh) probes a clean run of each binary
and injects one error per fresh copy of the fixture. Each observed
`write`, `writev`, `pwrite64` or `pwritev` gets ENOSPC and EIO. Each
`rename`, `renameat` or `renameat2` gets EIO. On this host the refs writers
used `write` and `rename` in Git, `writev` and `renameat` in ZiGit.
The harness requires exactly one injection marker in each fault trace.

Git writes the OID and newline separately. ZiGit writes them together.
Git appends a log record directly. ZiGit stages the previous contents
and the new record before renaming the log. The fixture lists the write
destinations in each program's order and checks the trace length.
The harness compares status by destination and errno. Extra log renames
have no Git equivalent and use the command's publication error status.

The checks cover a loose tag without a log, existing branches with and
without a log, a new nested branch, deletion of a packed annotated tag,
a packed nested branch and packed HEAD, switching HEAD with
`symbolic-ref -m`, a multi-ref `update-ref -m batch --stdin` transaction,
and advancing the checked-out branch via both HEAD and its full name.
The last two paths append both HEAD and branch logs.

Each ZiGit run must leave every file in its original or complete new
version. The test compares bytes with the original and a clean Git run,
checks missing files, rejects locks, unexpected files and newly empty
directories, then retries both binaries from the same post-fault state.
For nonzero exits the retry must also equal one clean Git execution.
Git can itself leave extra reflog records after a failed rename. Its
failed filesystem state is therefore not a template for the retry.

## Reproductions and fixes

Use independent copies of the fixtures in the scenario loop in
[tests/faults.sh](../../tests/faults.sh). On the archived binary, set
`REF_TRACE` to an absolute scratch file and prefix each command with
`tests/refsfaults_inject.py renameat:when=2:error=EIO` using absolute
paths for both executables. Use the indicated syscall and ordinal in
the table. The branch `main` points to `$first`, and `side` to `$second`.
Run the same command again without the injector.

| Operation | Fault in d2efc6c | Failure and correction |
| --- | --- | --- |
| `update-ref refs/heads/side "$first"` or update an unlogged or nested new branch | second rename | The ref advanced without the log. A retry saw the desired OID and skipped the record. Publish the log under the ref lock and restore it on failure. |
| `update-ref -m advance HEAD "$second"` or use `refs/heads/main` | second or third rename | A retry lost the branch record or recorded a different HEAD transition. Both logs now belong to the same update. |
| `symbolic-ref -m switch HEAD refs/heads/side` | second rename | Retrying logged a switch from the new target to itself. Publish HEAD last. |
| Same symbolic switch | `writev` number 2 or 3, ENOSPC or EIO | Git emits an error, switches HEAD and exits 0. ZiGit exited 1. Only a completely written log lock can now be published. Report the log error and finish the switch. Compare the resulting files with faulted Git and retry from that state. |
| `update refs/heads/side $first` followed by `create refs/heads/nested/new $second` on stdin | second or fourth rename | The first log could be missing or the second create could fail on retry because the ref was already visible. Each update finishes its logs before publishing its ref. |
| `git pack-refs --all` then `update-ref -d HEAD` | second rename | Removing the packed record first lost the old ID on retry. Publish the indirect logs with the common packed rewrite, then remove loose copies. |

[refs.zig](../../src/refs.zig) keeps an exclusive sibling lock for each
staged file. A temporary hard link preserves an existing log for rollback
without another data write. Failure restores it by rename or removes a
new log while the ref lock is held. A packed rewrite uses
`packed-refs.lock`. Git's equivalent data write targets `packed-refs.new`.

## Linked worktrees

[refsfaults.sh](../../tests/cases.d/refsfaults.sh) creates real worktrees
with `git worktree add`. On the baseline, running `rev-parse HEAD`,
`cat-file -t HEAD`, `symbolic-ref HEAD` or `update-ref HEAD HEAD^` inside
one failed repository discovery. The shared change in
[repo.zig](../../src/repo.zig) opens the common store for format detection,
loose object lookup, prefix resolution and object writes. It keeps the
private directory for HEAD and the index. [refs_worktree.zig](../../src/refs_worktree.zig)
resolves relative and absolute `commondir` values and classifies paths.

The exact cases prefixed with `refsfaults.` cover the following.

* `paths` checks `rev-parse --git-dir`, `--git-common-dir`,
  `--absolute-git-dir`, worktree flags, the top level, prefix and
  `--git-path` in a subdirectory.
* `objects` and `absolute-common` exercise SHA-256, packed refs, peeled tags,
  abbreviated objects, `:path`, `cat-file -p/-t`, shared config and a
  `hash-object -w` result read by Git in the main tree.
* `head`, `symbolic` and `detached` check old-value verification,
  `symbolic-ref --short/-m`, branch and HEAD log bytes, reflog selectors
  and a detached HEAD.
* `private` and `batch` cover `refs/bisect`, `refs/worktree`,
  `refs/rewritten`, `--create-reflog`, `-d`, `--stdin`, enumeration via
  `show-ref` and `for-each-ref`, and packed deletion alongside loose writes.
* `lock` and `private-lock` verify contention diagnostics and preservation
  of another writer's shared or private lock.

## Verification

The sandbox denied PTRACE_TRACEME. The default strace path remains
untested here. With `ZIGIT_FAULT_INJECTOR` set, object and config tests
use the supplied injector. Ref tests use the bundled
[seccomp notification helper](../../tests/refsfaults_inject.py) because
the original F2 filter cannot count calls. The helper needs Python,
libseccomp and Linux notification support only for testing.

```sh
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" TMPDIR="$PWD/.zig-cache/tmp"
export ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"
mkdir -p "$TMPDIR" .zig-cache/before
git archive d2efc6c | tar -x -C .zig-cache/before
(cd .zig-cache/before && zig build)
bash tests/faults.sh .zig-cache/before/zig-out/bin/zigit
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^refsfaults\.'
```

Negative controls, then the same differential selection against the new binary

```text
refs: 85 ZiGit injections, 74 Git injections
faults: pass=101 fail=15
pass=0 fail=10 known=0
pass=10 fail=0 known=0
```

Final results for `zig build test --summary all`, `zig build diff`,
`zig build faults` and `zig build upstream`

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
test success
+- run test 19 pass (19 total) 1s MaxRSS:6M
   +- compile test Debug native success 477ms MaxRSS:152M

git: git version 2.43.0  zigit: zigit version 0.0.1
pass=356 fail=0 known=4
refs: 85 ZiGit injections, 74 Git injections
faults: pass=116 fail=0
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
```

Upstream totals are **620 passed, 0 failed, 275 skipped**. The existing
t1400.173 skip was removed. No script or skip was added. t1407 primarily
exercises Git's own `test-tool ref-store` API. The four known differential
cases remain the F1 corruption cases.

## Limits

* Atomic publication is per path. Completed updates in a batch remain
  visible if a later one fails. Replaying an already-published conditional
  create or compare-and-swap can fail. The tested batch updates an existing
  ref first and creates a new one last. There is no transaction journal.
* Rollback assumes a single injected error, hard links for existing logs
  and a working cleanup path. Crash recovery, persistent I/O failures,
  external appends bypassing locks and power-loss durability are untested.
  Logs are still copied in memory. Most injected-error text differs from Git.
* The linked-worktree scope covers the current worktree and its shared
  store. Explicit cross-worktree names such as `main-worktree/HEAD` and
  `worktrees/<id>/HEAD`, a `GIT_COMMON_DIR` override, worktree-specific
  config overlays and full path classification are outside these cases.
  The config and index commands were not adapted for linked worktrees.
  Packed objects remain outside the loose object reader.
