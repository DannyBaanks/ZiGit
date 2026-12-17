# F10 plumbing

Base `d758ff3` on branch `swarm/f10-plumbing`. The sandbox marks the clone's
Git metadata read-only. Commits use a private copy under
`.zig-cache/git` and the handoff is `.zig-cache/plumbing.bundle`.
The implementation uses Zig 0.16 and the repository's own libraries.
Git 2.43.0 supplies fixtures, expected results and upstream scripts.
These commands never update refs, objects or the index.

## Commands

* cat-file supports --batch, --batch-check, --batch-command, info,
  contents, flush, --buffer, --no-buffer, -z and -Z. Requests are read
  incrementally. Buffered commands wait for flush or EOF. A per-request
  arena releases temporary object data while preserving the pack cache.
  The six format atoms are objectname, objecttype, objectsize,
  objectsize:disk, deltabase and rest. --batch-all-objects enumerates
  unique loose and packed IDs, including unreachable objects and direct
  local shared-clone alternates. --unordered permits arbitrary order.
  Ordinary batch reads follow replacement refs. --follow-symlinks walks
  committed trees and reports dangling, notdir, loop and external targets
  without following links on the host filesystem.
* ls-tree supports -r, -t, -d, -z, -l/--long, --name-only, --name-status,
  --object-only, --full-name, --no-full-name, --full-tree, --abbrev[=N]
  and --format. Fields include objectmode, objecttype, objectname,
  objectsize, objectsize:padded and path. Filters are literal, relative
  to the caller or anchored with :/ or :(top). Trailing slashes force
  descent. The index command's quoting code handles non-NUL names.
* ls-files supports ordinary globs across directories and explicit
  glob, icase, top, literal and exclude pathspec magic. Patterns are
  applied to cached and untracked output. --error-unmatch checks each
  positive pattern against the index.
* for-each-ref supports refname, symref, HEAD, flag, worktreepath,
  upstream and push tracking, ahead-behind, objectname, objecttype,
  objectsize, disk size, deltabase, tree, parent, numparent, tag, type,
  object, raw, author/committer/tagger/creator identities and dates,
  subject, body, contents, trailers and describe. Includes strip/lstrip,
  rstrip, short lengths, email trimming and local parts, simple mailmap
  pairs, date modes and common format directives. A leading star follows
  one annotated tag for object fields. Nested if/then/else/end and align
  blocks quote their result at the outer level with --shell, --perl,
  --python or --tcl. Multiple --sort keys use last-key priority, with
  numeric fields, descending order, version:/v: and --no-sort. Also
  supports --count, --ignore-case, --stdin, --exclude, --omit-empty,
  --points-at, --merged, --no-merged, --contains and --no-contains.
  Reachability uses F8 log.Walker. The date and alignment code reuses
  log_date and history_pretty.
* rev-parse adds --show-cdup, relative --git-common-dir, --path-format,
  --resolve-git-dir, --local-env-vars, --sq, --sq-quote, --flags,
  --no-flags, --revs-only, --no-revs, --disambiguate, --bisect,
  --is-shallow-repository, --show-object-format, basic superproject
  detection and ISO UTC age flags. --default works with paths and
  verification. The extended parser reuses F8 history.Set for revision
  expansion and delegates ordinary invocations to the existing parser.
* show-ref --exclude-existing[=prefix] filters standard input by final
  refname, removes the peeled suffix and warns about invalid names.

## Integration

New implementation files are in src/cmd_plumbing.zig and src/plumbing*.zig.
The shared source edits are limited to dispatch in main.zig, a glob hook
in cmd_index.zig, the exclusion hook and exposed match/path helpers in
cmd_refs.zig, correction of the explicit GIT_DIR worktree default there,
and exposure of the F8 describe helpers with an optional empty result in
history_names.zig. The object store, index codec, config reader, ref
transactions, history walker and fault probes are unchanged.

## Differential evidence

[The plumbing cases](../../tests/cases.d/plumbing.sh) contain 41 tests,
40 exact and one exit-mode usage test. The baseline was built by extracting
git archive d758ff3 into .zig-cache/before and running zig build there.
The same driver, Git oracle and case file ran against both binaries.

~~~text
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^plumb\.'
pass=0 fail=41 known=0
bash tests/diff.sh zig-out/bin/zigit '^plumb\.'
pass=41 fail=0 known=0
~~~

For the reproductions below, start with a committed top.c and dir/a.c,
plus dir/sub/b.c. Use the named tests for complete fixture setup. The
BASE binary lacked the batch protocol and ls-tree, treated most new
revision flags as literal output, accepted only simple ref formats and
matched literal index paths.

| Case group | Minimal reproduction | Difference corrected |
| --- | --- | --- |
| batch-check, contents, command | printf "info HEAD\\ncontents HEAD:top.c\\nflush\\n" piped to cat-file --batch-command --buffer | Queue commands until flush. With -z read NULs, with -Z also write NULs after headers and data. |
| batch-format, format-error | echo "HEAD  a b" piped to cat-file --batch-check="%(rest)" | Split only when rest occurs, skip the separating whitespace and preserve the remaining bytes. Diagnose an unterminated atom. |
| batch-ambiguous | Store the blobs from printf 142 and printf 784, then feed 8324 to cat-file --batch-check | Emit the ambiguous record and candidate hints instead of a missing record. |
| batch-packed, sha256 | Make successive similar blobs, run git repack -ad, then cat-file --batch-all-objects --batch-check="%(objectsize:disk) %(deltabase)" | Use the pack entry span and immediate base. Full objects have a zero ID of the active hash length. |
| batch-links, relative | Commit dir/link pointing to ../top.c, then query HEAD:dir/link with --follow-symlinks. From dir query HEAD:../top.c. | Resolve tree links against their containing directory and relative expressions against the caller. |
| t1006.240–242 | Clone with git clone -s and feed the enumerated IDs back to cat-file --batch | Read the same alternate stores during lookup and enumeration. |
| tree-recursive, paths, format, top | From dir run ls-tree --abbrev=0 HEAD :/top.c and ls-tree HEAD sub/ | Preserve full hashes for zero length. Distinguish listing a tree from listing its children. |
| files-globs, magic, unmatched | ls-files "*.c" followed by ls-files ":(glob)dir/*.c" | Only the ordinary star crosses slashes. Report unmatched original arguments together. |
| rev-paths, env, local, info | From dir run rev-parse --show-cdup --git-common-dir. Repeat --show-prefix with GIT_DIR=../.git. | Return ../ and ../.git in the first call and an empty prefix in the second. |
| rev-quotes, filter, default | rev-parse --default HEAD -- dir and rev-parse --no-revs --max-count=4 HEAD -- dir | Insert the fallback before paths. Separate option filtering from revision filtering. Preserve the two distinct shell quoting conventions. |
| rev-verify-default, t1503.9 | rev-parse --verify HEAD --default HEAD | An intermediate F10 build emitted a second revision here. Defer verified output so the explicit revision wins, preserving BASE's behavior. |
| rev-disambiguate | Use the two blobs above with rev-parse --disambiguate=8324 | List both IDs in order. |
| show-exclude | Feed "abc refs/heads/new^{}" to show-ref --exclude-existing=refs/heads | Preserve the prefix and strip the peeled suffix. |
| each-objects, date, message | Create an annotated tag. Run for-each-ref --format="%(*subject) %(taggerdate:iso) %(contents:size)" | Use the immediate target for the star field and tag data for ordinary fields. |
| each-blocks, quote, bad | for-each-ref --shell --format="%(if)%(HEAD)%(then)yes%(else)no%(end)" | A space for a non-current ref is false. Quote the complete result once and reject unclosed blocks. |
| each-sorts, filter | Tag v2 and v10 and run for-each-ref --sort=v:refname refs/tags | Numeric version components sort 2 before 10. |
| each-reach, upstream | Branch Topic, commit again and run for-each-ref --contains=Topic --no-contains=HEAD | Apply positive and negative ancestry sets separately. Reuse reachable commits for tracking counts. |
| each-describe, trailers | for-each-ref --format="%(describe:tags) %(trailers:unfold)" | Allow empty descriptions and unfold continued trailer values. |

A separate pipe check against Git kept stdin open, sent info and contents
under --batch-command --buffer -Z, checked that output waited for flush,
then verified the final queued request was drained on EOF.

## Git 2.43.0 upstream scripts

The wrapper dispatches the command under test in each listed script.
Git builds fixtures. The counters include setup and cleanup. Exact skips
and reasons are in [skips.txt](../../tests/upstream/skips.txt).

~~~text
t3101-ls-tree-dirname: 19 passed, 0 failed, 0 skipped
t3102-ls-tree-wildcards: 3 passed, 0 failed, 1 skipped
t3103-ls-tree-misc: 10 passed, 0 failed, 0 skipped
t3104-ls-tree-format: 19 passed, 0 failed, 0 skipped
t6300-for-each-ref: 359 passed, 0 failed, 59 skipped
t6301-for-each-ref-errors: 6 passed, 0 failed, 0 skipped
t6302-for-each-ref-filter: 43 passed, 0 failed, 0 skipped
t1500-rev-parse: 76 passed, 0 failed, 0 skipped
t1006-cat-file: 220 passed, 0 failed, 33 skipped
9 suites: 755 passed, 0 failed, 93 skipped
~~~

t1006 skips unrelated --allow-unknown-type, --textconv, --filters
and --path cases. t3102.4 is marked as a known breakage in Git's own
script. The runner requires an explicit skip because its counters do
not include expected failures. t6300 skips tests gated on the upstream
TTY, GPG or GPG2 prerequisites, including tests that inherit the GPG
prerequisite from an earlier block. SSH signature verification is also
skipped. Formatting signature text is separate from verifying it.

## Open differences

* --parseopt needs its own option specification parser and help generator
  and remains deferred. Git's complete classification of revision flags
  and mixtures of revision sets, paths and --verify are incomplete. For
  example, rev-parse --revs-only --pretty=oneline HEAD currently retains
  that flag where Git drops it. Date parsing for --since and --until
  covers numeric ISO calendar fields. Relative language and arbitrary
  time zones remain outside the F2 date parser.
* Local date modes use UTC in the isolated runner. The formatter covers
  common numeric directives and abbreviated English weekdays and months.
  For example, for-each-ref --format="%(authordate:format:%A)" prints a
  literal %A instead of a full weekday. Alignment counts bytes and case
  folding is ASCII. Version ordering lacks configurable prerelease
  suffixes. Color support is limited to basic explicit colors. There is
  no external signature verifier. Mailmap lookup handles simple pairs
  in a working tree .mailmap. Custom trailer rules and complex push and
  fetch refspec selection are incomplete.
* --batch-all-objects inherits F9's in-memory inventory and pack limits.
  --unordered permits the same order as sorted mode. Alternate lookup
  handles direct local paths ending in objects, without nested alternates
  or complete name resolution through alternates. Ambiguous blob prefixes
  include Git's hints. Extra commit titles and dates in ambiguous object
  hints are not implemented. Tree link handling is bounded and does not
  follow index symlinks. The batch reader inherits the stricter object
  corruption checks of the existing store.
* ls-tree has no negative pathspec language. ls-files does not implement
  attr magic or every escaping rule. Usage text is abbreviated. No CLI,
  transport, self-hosting or attribute work is included.

## Full verification

The shell exported TMPDIR and ZIG_GLOBAL_CACHE_DIR beneath .zig-cache.
The private Git directory was used only for commits and bundling.
Ptrace returned EPERM. Faults used the bundled seccomp notification
injector at tests/refsfaults_inject.py. No writer or probe changed.

Debug identity lookup in F3 triggers Zig's unexpected errno trace when
the sandbox denies socket creation during hostname lookup. The following
focused command returned the same three failures on the BASE and final
Debug binaries.

~~~text
bash tests/diff.sh zig-out/bin/zigit '^f3\.commit\.(implicit-author|missing-ident|implicit-committer)$'
pass=0 fail=3 known=0
failed: f3.commit.missing-ident f3.commit.implicit-committer f3.commit.implicit-author
~~~

The approval request to run outside the sandbox was rejected. The full
differential run therefore used ReleaseSafe, which keeps runtime safety
checks and omits Zig's Debug-only unexpected errno trace. No cases,
environment identities, or expected results were changed to work around
this. An earlier integration run used a binary built before the final
six test additions. The following results are for the final source.

~~~text
zig build test -j2 --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
zig build diff -Doptimize=ReleaseSafe -j2 --summary all
pass=939 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults -j2 --summary all
faults: pass=250 fail=0
Build Summary: 3/3 steps succeeded
faults success
zig build upstream -j2 --summary all
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
~~~

Summing the per-script counters gives the full upstream total.

~~~text
100 suites: 4134 passed, 0 failed, 1937 skipped
~~~
