# F2 refs, HEAD and reflogs

The files backend uses Zig 0.16.0 and the existing object reader. Git 2.43.0 is the oracle. All configuration values used here come from `Config.get`. No edits to `src/config.zig` or to the F1 case list.

## Results

The clone started at `2e6d9490449fb3f407a918c53b915bb229330aa8`. Scratch directories, the compiler cache and the archived baseline build were kept under the clone's `.zig-cache`. The sandbox mounted the checkout's Git metadata read-only. Approval requests to write the index failed. The local commits were therefore made with the same working tree and separate Git metadata rooted at `.zig-cache/commits.git`, on `swarm/f2-refs` starting at that same commit. The incremental bundle is `.zig-cache/f2-refs.bundle`. The working files are also present in the checkout.

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 18/18 tests passed
test success
+- run test 18 pass (18 total) 1s MaxRSS:6M
   +- compile test Debug native success 500ms MaxRSS:149M
```

`zig build diff`

```text
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=197 fail=0 known=4
```

All 69 cases in [refs.sh](../../tests/cases.d/refs.sh) use exact comparisons. The known differences are the existing F1 corruption cases. Negative control with a fresh `git archive 2e6d949` build and the current tests, using `bash tests/diff.sh .zig-cache/base/zig-out/bin/zigit '^refs\.'`

```text
pass=0 fail=69 known=0
```

`zig build faults` **failed in the sandbox**.

```text
faults: pass=15 fail=12
```

The host denied `strace` with `PTRACE_TRACEME: Operation not permitted`. An approval request to run outside the sandbox failed. This invalidates the injection results, including expected failures that can appear to pass when tracing itself fails. The existing script covers loose object writes. No changes were made to its counters or assertions.

`zig build upstream`

```text
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
t1400-update-ref: 190 passed, 0 failed, 1 skipped
t1401-symbolic-ref: 25 passed, 0 failed, 0 skipped
t1402-check-ref-format: 99 passed, 0 failed, 0 skipped
t1403-show-ref: 20 passed, 0 failed, 0 skipped
t1503-rev-parse-verify: 12 passed, 0 failed, 1 skipped
```

Totals from the test-lib summaries are **423 passed, 0 failed, 218 skipped**, including **346 passed, 0 failed, 2 skipped** for the added scripts. The wrapper sends the new commands to ZiGit and passes Git's test-selected initial branch to ZiGit's existing `init -b`. This lets the scripts that request `main` create that branch. Other operations such as checkout, commit, pack-refs and reflog are performed by built Git. The two new skips are t1400.173 (linked worktree discovery and private refs) and t1503.7 (approximate relative dates). See [skips.txt](../../tests/upstream/skips.txt).

## Implemented and exercised

| Area | Behavior | Differential cases, all prefixed with `refs.` |
| --- | --- | --- |
| Storage and resolution | SHA-1 and SHA-256, loose refs overriding packed records, peeled lines, sorted enumeration, detached and symbolic HEAD, up to five lookups in a chain. Shared resolver for object consumers, including full and abbreviated hex, Git namespace order, ambiguity warnings, `@`, `^{}`, typed peels, `^`, `~`, numeric reflog entries, UTC calendar selectors and root-relative tree paths. | head, suffixes, wrong-kind, ambiguous, packed, tree-path, log-index, log-date, log-gap |
| Ref names | `check-ref-format` with normalization, one-level toggles, refspec patterns and branch names, including previous checkout expansion in a repository. | format, branch, checkout, checkout-ceiling |
| Writes | `update-ref` with old-value verification, `-d`, `--no-deref`, `-m`, `--create-reflog`. Exclusive locks and rename for loose refs, packed rewrites and logs. Removes deleted logs and prunes nested empty parents. Existing logs continue even with automatic creation disabled. Creates HEAD, branch, remote and notes logs by default in non-bare repositories, along with support for `always`. | log, log-policy, log-bare, log-default, delete, prune, stale, stale-delete, missing-old, already, invalid-new, invalid-old, bad-name, noncommit, missing, lock, packed-lock, df, detached, head-lock, safe-delete, broken, bad-policy, log-readonly, ref-readonly |
| Transactions | `update-ref --stdin` with newline and `-z` protocols, quoted fields, update/create/delete/verify, option no-deref, start/prepare/commit/abort, flushed responses and locks held between prepare and commit. | stdin, stdin-abort, stdin-stale, stdin-dup, stdin-sym, stdin-z, stdin-zempty, stdin-quote, stdin-large, batch-df |
| Symrefs | `symbolic-ref` read, set, delete, quiet, short, no-recurse and message options, including dangling targets. | symref, sym-depth, sym-lock, sym-bad, sym-real, sym-dangling, detached |
| Listing | `show-ref` with patterns, head, heads, tags, verify, exists, hash with optional length, dereference, quiet. `for-each-ref` default and custom formats with refname, objectname, objecttype, symref, short forms, percent escapes, sorting by refname and literal or glob patterns. | show, show-verify, show-exists, show-bad, show-loose, each, each-pattern, each-ambiguous, each-invalid |
| Revisions and paths | `rev-parse` for plain revisions, verify, quiet, short lengths, symbolic-full-name, abbrev-ref, git-dir, absolute-git-dir, is-bare-repository, is-inside-work-tree, show-toplevel, show-prefix and git-path. | rev, rev-verify, rev-unborn, rev-ambiguous, rev-path, rev-bare |

## Divergences found and fixed

Use a fresh repository with two commits on master, a configured identity and UTC. Run each example independently with `G=git` and with `G` pointing to ZiGit. The baseline lacked the new commands and could only resolve hex names. The cases above also preserve these fixes made during implementation.

| Minimal reproduction | Expected and corrected behavior |
| --- | --- |
| `$G cat-file -t 'HEAD^{blob}'` | The wrong-type diagnostic names the tree reached through the commit. |
| `git tag master HEAD^ && $G rev-parse --abbrev-ref HEAD master` | Keep the unambiguous `heads/master` spelling and diagnose the ambiguous argument. |
| `git pack-refs --all && $G update-ref HEAD HEAD^ && $G update-ref -d HEAD` | Remove the loose override and packed copy. Append a zero transition to HEAD's log and remove the branch log. |
| `$G update-ref -m "  a   b " HEAD HEAD^ && cat .git/logs/HEAD` | Normalize message whitespace and use the supplied committer identity, epoch and offset. A missing message has no tab. |
| `GIT_COMMITTER_DATE="2005-05-26 23:30" $G update-ref HEAD HEAD^` | Accept the UTC calendar format used by t1400. Date lookups also handle gaps, earlier-than-history and inconsistent last entries. |
| `$G rev-parse -q --verify 'master@{999}'` | An exhausted existing log exits 128 silently. |
| `git checkout -q --detach HEAD^ && mkdir sub && (cd sub && GIT_CEILING_DIRECTORIES="$OLDPWD" $G check-ref-format --branch '@{-1}')` | Do not resolve a checkout from above the discovery boundary. |
| `printf 'verify HEAD HEAD\n' \| $G update-ref --stdin` | Git logs a zero new ID for an indirect verify without changing the branch. |
| `printf 'start\ncreate refs/heads/aa/b HEAD\nprepare\nabort\n' \| $G update-ref --stdin` | A successful explicit abort preserves the prepared ref directory, removes lock files and publishes no values or logs. |
| `printf 'create refs/a\0\0' \| $G update-ref --stdin -z` | A missing NUL-framed create value gets a missing-value diagnostic. |
| `printf 'update refs/heads/master HEAD\noption no-deref\nupdate HEAD HEAD^\n' \| $G update-ref --stdin` | Reject duplicate indirect HEAD writes before publication and name the referent. The analogous symref conflict names the alias. |
| `(ulimit -n 32; for i in {1..40}; do echo "create refs/heads/n$i HEAD"; done \| $G update-ref --stdin)` | Close staged file descriptors and share pinned parent directories while retaining lock entries. |
| `printf 'create refs/heads/p/n HEAD\ncreate refs/heads/p HEAD\n' \| $G update-ref --stdin` | Reject conflicting ancestor and child names before a rename can expose a partial batch. |
| `$G update-ref -d config` or `$G update-ref -d logs/HEAD` | Reject unsafe deletion names. Broken ref contents also fail closed. |
| `git config core.logAllRefUpdates junk && $G update-ref HEAD HEAD^` | Reject an invalid boolean before writing. |

## Fault checks and remaining limitations

The differential cases pre-create branch, HEAD and packed locks, verify stale old IDs and exercise read-only ref and log directories. They inspect actual log bytes, original refs and parent directories. A separate local write-failure probe used fresh repositories with two commits, a tag named example and `git pack-refs --all`. For each command it ran `(trap '' XFSZ; ulimit -f 0; "$G" ...)`, compared sorted SHA-256 sums of all files under `.git` before and after, retried ZiGit without the limit and ran `git fsck --strict`. Both binaries produced the following outcomes.

| Command | Exit | Files |
| --- | ---: | --- |
| `update-ref HEAD HEAD^` | 128 | unchanged |
| `symbolic-ref HEAD refs/heads/b` | 1 | unchanged |
| `update-ref -d refs/tags/example` | 1 | unchanged |

For a tracing-enabled host, the outstanding writer checks are ENOSPC/EIO during each staged write and EIO at each rename, including `packed-refs.lock` and log files. Check the old or new complete file at each path, no stray locks, and successful retry. The files backend publishes individual paths atomically. There is no crash journal or rollback of earlier renames after a later publication failure. Reflogs are staged by copying the old file, so long logs cost memory and concurrent external appends outside the ref locking protocol are unsupported.

Other boundaries are packed **objects** (the existing object store reads loose objects), linked worktrees, alternate ref backends, full Git date and timezone parsing, identity auto-detection outside environment and local config, and unusual malformed repository diagnostics. Reflog dates without an explicit raw offset use UTC. Lock conflicts fail immediately. The stdin reader bounds an individual record to its 64 KiB buffer. Full revision-set algebra, pathspec processing, `show-ref --exclude-existing`, the broader for-each-ref atom and sorting language, and complete usage diagnostics are outside this pass. No claim is made for t1500.
