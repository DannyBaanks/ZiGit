# F11 patches and mail

This work targets Git 2.43.0 on top of `4690324`. All eight commands run in
ZiGit. The shell tests use Git to prepare input, determine expected behavior
and inspect the resulting index, objects and history.

## Commands

* `apply` reads traditional unified diffs, Git headers and one or more patch
  files or stdin. It handles creation, deletion, mode changes, renames,
  copies, symlinks, missing final newlines, quoted paths and reverse patches.
  Git binary literals and deltas use base85 decoding, the existing zlib and
  delta implementations, and blob ID checks. Binary blocks and reconstructed
  deltas have a 256 MiB limit.
* Output and destination options include `--check`, `--stat`, `--numstat`,
  `-z`, `--summary`, `--apply`, `--index`, `--cached`, `-R`, `-p<n>`,
  `--directory`, ordered `--include` and `--exclude` rules, `-q` and `-v`.
  Matching searches nearby lines, respects start and end constraints,
  and can reduce context with `-C<n>`. It supports `--unidiff-zero`,
  `--recount`, `--no-add`, `--inaccurate-eof`, `--allow-empty`,
  `--ignore-whitespace`, `--ignore-space-change` and
  `--whitespace=nowarn|warn|fix|error|error-all`. It reads apply settings,
  `core.whitespace` and per-path whitespace attributes.
* `apply --reject` can keep successful hunks and write rejected hunks to
  `.rej`. `--3way` resolves the preimage blob, applies the patch to it and
  uses `merge_file` for the three inputs. Conflicts leave unmerged stages
  and, unless cached, worktree markers. These two modes intentionally
  publish partial results with exit status 1.
* `format-patch` uses the revision set, log walker, commit message and date
  helpers and the existing diff renderer. It walks non-merge commits in
  series order. It supports a starting commit, ranges, `-<n>`, `--root`,
  `--stdout`, `-o`, numbered files and subjects, `--cover-letter`,
  `--subject-prefix`, `--signoff`, explicit `--base=<commit>` with
  prerequisite IDs, `--zero-commit`, `--ignore-if-in-upstream`, reroll
  counts, signature and suffix options, basic From, To, Cc and UTF-8
  encoded headers.
* `mailsplit` writes numbered files for mbox, mboxrd and bare input with
  `-b`. It supports `-o`, `-d`, `-f` and `--keep-cr`. `mailinfo` splits
  metadata, body and patch. It handles folded and encoded words,
  quoted-printable, base64 and common multipart messages. Options include
  `-u`, `-n`, `-k`, `-b`, `--scissors`, `--message-id`,
  `--no-inbody-headers` and `--quoted-cr`. Conversion covers Latin-1 to
  UTF-8 and UTF-8 pass-through.
* `am` replays the mailbox one message at a time, with `--3way`,
  `--signoff`, `--keep`, `--keep-non-patch`, `--abort`, `--skip`,
  `--continue`, `--quit`, `--retry`, `--show-current-patch`, empty mail
  handling, date options and common patch and mail options. After a direct
  application failure, `-3` reconstructs the ancestor and patched trees
  from preimage IDs and calls the existing tree merge.
* `interpret-trailers` reads stdin or files. It handles configured aliases
  and separators, `--trailer`, `--where`, `--if-exists`, `--if-missing`,
  `--trim-empty`, `--only-trailers`, `--only-input`, `--unfold`, `--parse`,
  `--no-divider` and in-place replacement. `stripspace` uses commit
  cleanup and supports `-s` and `-c` with the configured comment character.
  `patch-id` supports stable, unstable and verbatim modes, the corresponding
  config settings, binary index lines and multiple commits on stdin.

## Publication and recovery

For indexed writes the existing merge batch holds the index lock from the
initial read through publication. The patch planner checks paths, modes,
preimages and hunks before staging output. It checks the resulting index
for file and directory conflicts. Worktree-only application uses a batch
without an index lock. Worktree files, index and mail state use exclusive
sibling locks and rename. The batch retains hard links for rollback until
publication succeeds. A failed publication can leave complete unreferenced
objects. The rollback model assumes a recoverable I/O failure, stable
parent directories and no concurrent worktree writer. It does not provide
crash recovery after a power loss.

Mail setup saves `ORIG_HEAD`, numbered messages, `next`, `last`,
`abort-safety` and options under `.git/rebase-apply`. Each successful step
updates the index, worktree, progress, HEAD and reflog together. A stopped
message retains `info`, `msg`, `patch`, `final-commit` and `author-script`.
A later failure can leave a resumable session and earlier commits intact.
Continuation reparses the numbered mail and uses the saved final message.
Abort checks for a moved HEAD and preserves an initially dirty index.
Cleanup removes known state files and leaves unknown files alone.

The shared edits are two dispatch lines in `src/main.zig`, public visibility
for `cmd_commit.cleanup`, an optional index lock and worktree byte staging
in `merge_store.Batch`, and a wrapper in `merge.zig` so that mail replay can
omit writing an extra automatic merge tree. Other merge callers retain
their original behavior.

## Differential evidence

All 85 cases in `tests/cases.d/patch.sh` use exact mode. The cases cover
39 apply operations, 12 format-patch scenarios, 13 am scenarios, 3 mailbox
splits, 4 mailinfo cases, 7 trailer cases, 3 stripspace cases and 4 patch ID
cases. They compare output, diagnostics, status and repository snapshots.
Selected cases also print raw commits, reflogs, worktree bytes, unmerged
stages, decoded index entries and mail state.

Reproduce any row by setting the filter to the case name, for example

```sh
bash tests/diff.sh zig-out/bin/zigit '^patch\.cached-parent$'
```

| Regression case | Minimal input and corrected behavior |
| --- | --- |
| `patch.traditional` | Apply a one-line unified diff with `-p0` outside a repository. Worktree staging uses the command allocator without accessing a repository. |
| `patch.stat` | Reverse a multi-file diff with `-R -z --numstat`. Reverse the file order as well as the counts. |
| `patch.binary-invalid` | Replace the preimage of a binary patch before applying it. The diagnostic includes the actual blob ID. |
| `patch.three`, `patch.three-add` | Stage a nonoverlapping edit or independently add the same path and use `-3`. Store the reconstructed postimage and handle an empty add/add base. |
| `patch.symlink-new` | Combine a new symlink with creation below it in one cached patch. Reject the descendant before publishing. |
| `patch.ws-attr` | Set `f -whitespace` and add trailing spaces with `--whitespace=error`. The path attribute overrides the default rule. |
| `patch.recount-context` | Run `--recount -C0` with only a mismatched context line. Report a failed hunk instead of trimming the same line twice. |
| `patch.cached-parent`, `patch.cached-child` | Stage `d` and apply a cached creation of `d/file`, or reverse the roles. Fail with status 128 and keep the existing index writable by `git write-tree`. |
| `patch.index-atomic`, `patch.reject-partial` | Break the second file or second hunk. Ordinary indexed application keeps both originals. Reject mode records only the failed hunk. |
| `patch.format-prereq` | Format `-1 --base=HEAD~2`. Include the stable ID for the intervening commit. |
| `patch.format-upstream` | Make equivalent changes on two branches and use `--ignore-if-in-upstream`. Omit the already represented change. |
| `patch.am-conflict` | Replay a conflicting mail with `-3` and abort. Preserve the reconstructed trees and matching reflog without an extra automatic merge object. |
| `patch.am-resume-git` | Stop Git on a conflict, stage a resolution and continue in ZiGit. Reuse the saved message and original author. |
| `patch.am-empty` | Replay an empty commit, then use `--allow-empty`. Record the empty commit and clean the session. |
| `patch.mboxrd` | Split a CRLF mailbox containing `>>From`. Unescape one level and normalize line endings. |
| `patch.trailer-parse` | Parse a folded trailer followed by a patch divider. Unfold the value and omit the patch. |

The F11 section of `tests/faults.sh` prewrites blobs so failures exercise
publication. It counts syscalls per process and injects ENOSPC and EIO on
writes and EIO on renames. It checks both files and the index for
`apply --index`, and early and later writes in the initial `am` batch.
Each failure must leave a byte-identical fixture and permit a successful
retry, an inverse Git apply check and strict fsck.

## Open divergences

* The apply transaction cannot replace a parent file or symlink with a
  directory in the same worktree batch. It refuses unsafe traversal and
  does not implement `--unsafe-paths`. Gitlinks, rerere recording and
  `--build-fake-ancestor` output are outside this implementation. Some
  traditional or partially quoted filenames, invocation inside the Git
  directory, whitespace-normalized context, CRLF and inaccurate EOF still
  differ. Inputs are buffered in memory. The one GiB upstream test is
  disabled with the EXPENSIVE prerequisite.
* Format-patch uses the existing text diff renderer. It does not generate
  Git binary blocks, even with `--binary`. Automatic base selection, branch
  descriptions, automatic cover letter policy, notes, threading, reply
  headers, MIME attachments and interdiff are incomplete or unavailable.
  Long and non-ASCII header wrapping, unusual signoff placement, diff
  options, path filters and output naming can differ. Prerequisite and
  upstream equivalence IDs use SHA-1.
* Maildir, StGit, Mercurial and Pine control messages are unsupported.
  The mail reader handles a subset of MIME and author formats. Nested
  multipart selection, unusual in-body headers and malformed authors may
  differ. There is no general charset library or conversion to arbitrary
  target encodings.
* Am does not run mail hooks or rerere. Filter interactions and a conflict
  involving an unborn branch and an untracked file differ. Resuming does
  not honor arbitrary edits to `author-script` or restore all apply options.
  Dates are read from common mail date formats. State cleanup assumes a
  known mail session layout.
* Trailer aliases and policies do not execute `trailer.cmd` or
  `trailer.command`. Error reporting and usage text for unsupported
  options, malformed input and I/O failures are incomplete across commands.

## Verification

The negative control used a separate build from `git archive 4690324`.
That revision has no dispatch for these commands. The same differential
filter was run on both builds.

```text
$ bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^patch\.'
pass=0 fail=85 known=0
$ bash tests/diff.sh zig-out/bin/zigit '^patch\.'
pass=85 fail=0 known=0
```

The upstream wrapper routes the command under test to ZiGit. Git supplies
fixtures and independent checks. The apply range omits the submodule
scripts t4134 and t4137. Individual skips and prerequisites are listed with
reasons in `tests/upstream/skips.txt`.

| Git 2.43.0 scripts | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| t4100–t4141 apply, 40 scripts | 364 | 0 | 33 |
| t4014 format-patch | 107 | 0 | 96 |
| t4150 am | 73 | 0 | 14 |
| t4151 am-abort | 18 | 0 | 2 |
| t4152 am-subjects | 13 | 0 | 0 |
| t5100 mailinfo | 44 | 0 | 6 |
| t7513 interpret-trailers | 78 | 0 | 16 |
| t0030 stripspace | 27 | 0 | 0 |
| t4204 patch-id | 24 | 0 | 0 |
| **F11 patch total, 48 scripts** | **748** | **0** | **167** |

The four full builds ran sequentially with `nice`, `-j1` and
`--summary all`. The faults build used
`ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"` for seccomp.
The log includes 15 passing apply and am probes. The four known
differential differences are existing corrupt-object cases.

Across the full upstream run, 160 scripts reported 7953 passed, 0 failed
and 2181 skipped. The runner separately skipped t0034-root-safe-directory
because it requires `GIT_TEST_ALLOW_SUDO=YES`. These totals include the
F11 scripts above.

```text
$ zig build test
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
$ zig build diff
pass=1133 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
$ zig build faults
faults: pass=286 fail=0
Build Summary: 3/3 steps succeeded
faults success
$ zig build upstream
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
```
