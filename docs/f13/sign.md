# F13 signing, mailmap, hooks and merge tools

Based on `85d05931` on `swarm/f13-sign`. Git 2.43.0 was the test oracle.
The sandbox mounted the clone's Git metadata read-only. I copied it once
to `.zig-cache/git` and committed with that GIT_DIR. The branch bundle is
`.zig-cache/sign.bundle`. The working tree has the changes, while the
original .git still points at the baseline.

## Scope

* `commit -S[<key>]`, `--gpg-sign[=<key>]`, `--no-gpg-sign`, annotated
  `tag -s`, `-u`, `--local-user`, `--no-sign` and two-parent automatic
  `merge -S`. The signer receives the unsigned bytes before the object
  writer or ref transaction sees a signed commit or tag. Commit signatures
  use folded gpgsig or gpgsig-sha256 headers. Tags append the armor.
  Configuration includes commit.gpgSign, tag.gpgSign, user.signingKey,
  gpg.format, gpg.program and the OpenPGP, SSH and X.509 program overrides.
* `verify-commit`, `verify-tag`, `-v`, `--raw`, multiple names, a limited
  tag format with %(tag), `log` and `show --show-signature`,
  log.showSignature, %G?, %GS, %GK, %GF, %GP, %GT and %GG. Verification
  detects the armor, extracts the original payload and invokes gpg,
  gpgsm or ssh-keygen. SSH uses allowedSignersFile, revocationFile and
  the commit or tag timestamp. Verification honors gpg.minTrustLevel.
* `check-mailmap [--stdin]`, log defaults and --[no-]use-mailmap,
  --[no-]mailmap, log.mailmap, %aN, %aE, %cN, %cE, %aL, %cL, author
  and committer filtering, shortlog including piped input, blame and
  commit --author lookup. Load .mailmap, mailmap.blob, then mailmap.file.
  Bare repos default to HEAD:.mailmap. A name-specific entry takes
  precedence over the email-only entry.
* The baseline made hooks directories but had no general runner.
  `hook run` accepts --ignore-missing, --to-stdin and trailing arguments
  after --. Hooks honor core.hooksPath. Commit runs pre-commit,
  prepare-commit-msg, commit-msg, post-commit and post-rewrite on amend.
  The pre-commit hook can update a staged index. Commit reads back the
  edited message. --no-verify and -n bypass pre-commit and commit-msg.
  There is limited GIT_EDITOR and core.editor support.
* Added pre-merge-commit, prepare-commit-msg, commit-msg and post-merge
  for ordinary merges, pre-rebase and post-rewrite for replayed picks,
  post-checkout for branch switches,
  paths, clone and worktree add, pre-auto-gc at the automatic GC
  threshold, and prepared, committed and aborted reference-transaction
  notifications. Merge, rebase and push accept --no-verify.
* Push passes the remote and URL and streams ref records to pre-push
  through a temporary file. Receive runs pre-receive, update,
  push-to-checkout when updateInstead uses a hook, post-receive and
  post-update. A rejected update rejects the batch.
* `column` handles plain, column, row, dense, nodense, width, padding,
  indent and line endings. `request-pull [-p]` uses native ls-remote,
  merge bases, shortlog and diffstat, including local:remote names,
  annotated tags and mismatch warnings.
* `merge-index [-o] [-q]` passes the three index stages and modes to
  a program or runs the internal merge-one-file implementation.
  `merge-one-file` uses the existing three-way merge and batch writer.
  Configured `mergetool` and `difftool` commands get LOCAL, REMOTE, BASE
  and MERGED. The tools support tool selection, GUI preferences, prompts,
  --no-prompt, trustExitCode and limited --tool-help. Difftool also
  supports --extcmd and --dir-diff with symlinks or copy-back. Conflicting
  worktree and temporary edits keep the temporary copy.

## Reproductions and controls

Run `bash tests/diff.sh zig-out/bin/zigit '^sign-'`. Each row corresponds
to case names in tests/cases.d/sign.sh, with the sign- prefix omitted.
The baseline was built with `git archive 85d05931` under .zig-cache/before.
The focused controls and the rerun including the existing f3.commit cases
used the same scripts, fixed identities and Git oracle.

```text
baseline ^sign-
pass=0 fail=28 known=0
rebuilt ^sign-|^f3.commit\.
pass=76 fail=0 known=0
```

An intermediate build deferred index publication for ordinary commits,
changing the files left after errors such as `git init -q && git commit -F absent`.
The first full run caught this regression in the existing f3.commit cases.
The fix restores the ordinary index refresh before identity and message
validation, while keeping abort-capable hooks on a private index.
The SSH tests share a disposable generated Ed25519 key across the two executions.

| Cases | Minimal setup and check |
| --- | --- |
| commit-fail, tag-fail | Set gpg.program=false. Run commit -S or tag -u. Compare diagnostics, status and paths. |
| ssh-create, ssh-verify | Set gpg.format=ssh and user.signingKey. Verify ZiGit objects in Git and Git objects in ZiGit, including log fields. |
| ssh-merge, ssh-config | Verify a non-fast-forward merge with Git. Set commit.gpgSign and tag.gpgSign, then use --no-gpg-sign. |
| unsigned | Run verify-tag on an unsigned annotated tag and verify-commit on HEAD. Check %G? and %GT. |
| mailmap | Add a mixed-case email mapping. Compare check-mailmap, log --author, shortlog and blame --porcelain. |
| mailmap-sources, mailmap-empty, mailmap-lookup | Combine HEAD:map and mailmap.file, map an empty old email, then look up the canonical name with commit --author. |
| hook-run | Configure core.hooksPath, run with --to-stdin and a spaced argument, and propagate exit 7. |
| hook-abort, hook-message | Reject commit -a and compare index bytes. Append to COMMIT_EDITMSG from both message hooks and repeat with -n. |
| hook-checkout, transaction | Switch branches and create a branch with update-ref. Compare arguments, phase names and stdin. |
| hook-checkout-file, hook-worktree, hook-clone | Restore a path, add a detached worktree and clone with core.hooksPath. Check the old and new IDs and branch flag. |
| pre-push, receive | Reject a push of HEAD to a bare repo. In a fresh repo record the receive hook sequence and arguments. |
| column, request-pull | Format eleven rows at width 20 in dense mode. Request an annotated release from HEAD~. |
| difftool, difftool-copy, difftool-trust | Compare LOCAL and REMOTE, edit a directory copy from an executable with spaces in its path, and trust an exit failure. |
| mergetool, merge-index | Resolve a content conflict by choosing REMOTE. Merge disjoint edits after read-tree -i -m and compare the worktree and stage zero. |

The first tag failure probe caught an incorrect exit code and a stray
TAG_EDITMSG. Git reports that path but removes it for this -m case.
The pre-commit probe showed Git writes the prospective tree before
rejecting commit -a. Complete unreachable objects can remain. The push
probe distinguished the pre-push stdout channel from hook run's stderr.
The mailmap tests exposed the empty old email case and the diagnostic for
mailmap.blob=HEAD: when the object is a tree.

The fault suite uses a deterministic signer, injects failures in writes
and renames with per-process occurrence counts for strace, checks refs,
locks and fsck and retries failed operations. The existing object writer
can retry an anonymous-file write with a named atomic file. In that case
the published refs must match the successful probe. Separate probes reject
pre-commit, prepare-commit-msg and commit-msg and compare index bytes
and refs. This host denied ptrace, so the runs used
`ZIGIT_FAULT_INJECTOR=$PWD/tests/refsfaults_inject.py`.

## Upstream tests

The harness selects the commands under test. Git sets up fixtures and
handles unrelated commands, including commit-tree and rebase in signing
fixtures. Skips and their reasons are in tests/upstream/skips.txt.
The new scripts alone produced the following results.

```text
t7610-mergetool: 19 passed, 0 failed, 11 skipped
t7800-difftool: 80 passed, 0 failed, 5 skipped
t6060-merge-index: 7 passed, 0 failed, 0 skipped
t9002-column: 15 passed, 0 failed, 0 skipped
t5150-request-pull: 10 passed, 0 failed, 0 skipped
t5571-pre-push-hook: 11 passed, 0 failed, 0 skipped
t1800-hook: 15 passed, 0 failed, 2 skipped
t7503-pre-commit-and-pre-merge-commit-hooks: 22 passed, 0 failed, 0 skipped
t7504-commit-msg-hook: 25 passed, 0 failed, 5 skipped
t4203-mailmap: 61 passed, 0 failed, 8 skipped
t7510-signed-commit: 1 passed, 0 failed, 26 skipped
t7030-verify-tag: 0 passed, 0 failed, 15 skipped
t7031-verify-tag-signed-ssh: 14 passed, 0 failed, 0 skipped
t7528-signed-commit-ssh: 25 passed, 0 failed, 4 skipped
305 passed, 0 failed, 76 skipped
```

The sandbox denied local sockets. The request for an unrestricted signing
run failed at approval. Git test-lib could not start gpg-agent in its
private home, so its GPG, GPG2 and GPGSM prerequisites failed, despite
gpg and gpgsm being installed. ssh-agent could not bind either. The
unrestricted TCP matrix approval also failed. The net_loopback.py port
probe returned the harness skip for the git and HTTP matrix.

For an independent OpenPGP verification check I imported the public
block of t/lib-gpg/keyring.gpg and ownertrust into a disposable GNUPGHOME
under .zig-cache with agent autostart disabled. I reconstructed the
multiply signed commit from t7510's embedded fixture using Git's test
identities and timestamp 1112912653 -0700. Git and ZiGit both accepted
`cbceced299d68bdfce3b95f182698f280f1da743`. Their verify-commit stderr
and log output for `%G?|%GT|%GS|%GK|%GF|%GP|%GG` matched byte for byte.
This did not exercise OpenPGP private-key signing or X.509.

## Remaining differences

* No commit-tree signing, tag -v, signing during replay or multi-head
  merge signing. SSH defaultKeyCommand and a complete verify-tag format
  engine are missing. Tag creation still needs a supplied message. The
  SSH verifier assumes a recent OpenSSH with verify-time support.
* Mailmap does not rewrite cat-file data or sizes. The existing
  for-each-ref parser is separate. Lookup scans entries linearly.
* Hook coverage excludes sendemail-validate as requested. Interactive
  rebase, rewrite mappings
  across interrupted rebases, merge continuation, recovery state after
  rejected merges and some linked-worktree and hook environment details
  remain incomplete. The receiver uses the existing atomic pack install
  and rollback path without a separate quarantine object directory.
  updateInstead without a hook has no default worktree updater.
* Column uses codepoint widths and lacks raw mode and terminal detection.
  Difftool lacks --no-index outside a repository, --rotate-to and --skip-to.
  Commands that expand unquoted temporary paths containing spaces can fail.
  Mergetool does not implement order files, hideResolved, all rerere
  interactions, Git's temporary naming conventions or full submodule
  worktree handling. Tool help and built-in launchers cover a subset.
  Ordinary text merges are the focus of merge-one-file. Conflict labels,
  mode changes, binary files and symlink cases need more work.
* Octopus continuation, --no-commit, --squash and --log remain as in
  F12. I prioritized verification of the earlier items.

New modules are src/sign*.zig and src/cmd_sign.zig. Integration touches
the commit, tag, log, shortlog, history filter, blame, merge, checkout,
rebase, diff, maintenance and transport command paths, plus commit_ident,
cmd_refs, cmd_wt, refs.Transaction and transport.installDecoded. Main only adds
dispatch. The object, index, tree and config storage libraries are unchanged.


## Final checks

Zig 0.16.0, one build at a time, with TMPDIR and ZIG_GLOBAL_CACHE_DIR
inside .zig-cache. The four known differential exceptions are pre-existing
corrupt object checks. Summing the upstream counters gives 245 scripts
with counts, 11138 passed, 0 failed, 2495 skipped. Seven more scripts
skipped entirely for credential-cache, loopback, Apache or sudo prerequisites.

```text
nice zig build -j1 test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
nice zig build -j1 diff --summary all
pass=1561 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
nice zig build -j1 faults --summary all
faults: pass=456 fail=0
Build Summary: 3/3 steps succeeded
faults success
nice zig build -j1 upstream --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
```
