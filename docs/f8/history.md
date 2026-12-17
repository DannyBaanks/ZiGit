# F8 history

The worker branch is `swarm/f8-history`, starting at `14d7dda`. The sandbox
mounts Git metadata read-only. Commits use `GIT_DIR=.zig-cache/git` in the
same working directory. The branch is bundled in `.zig-cache/history.bundle`.
The local commit identity is ZiGit history worker. Nothing was pushed.

Git 2.43.0 is the oracle. The behavioral references are the local Documentation
manuals for log, rev-list options, pretty formats and options, revisions, show,
tag, describe, name-rev and shortlog. ZiGit uses Zig 0.16 and its existing
libraries. The new commands do not invoke external Git.

## Coverage

* `history.zig` expands `A..B`, `A...B` including all best merge bases, omitted
  endpoints, `^A`, `--not`, `A^@`, `A^!`, `A^-` and `A^-n`. Ref selection
  includes `--all`, `--branches`, `--tags`, `--remotes`, glob patterns and
  `--exclude`. The rev-parse dispatch in `cmd_history.zig` handles sets,
  symbolic expansions and simple hideRefs exclusions. Ordinary single-object
  parsing still goes through cmd_refs. The small refs.zig changes expose
  treePath, change the ref sort as explained below and resolve `:/pattern` by walking commits reachable from refs and HEAD.
* The existing log walker keeps its priority queue, stable timestamp ties,
  topological and date ordering, first-parent traversal and count limits.
  Added author-date order, no-walk, parent bounds, path pruning, boundary and
  child information. Filters apply before skip and limit. Reverse applies to
  the limited output. Log and rev-list support `--ancestry-path[=commit]`,
  `--left-right`, `--boundary`, `--parents`, `--children`, `--min-parents`,
  `--max-parents`, merge selection, `--since`, `--until`, age limits and
  `--author`, `--committer`, `--grep`, `-i`, `-E`, `-F`, `--all-match`,
  `--invert-grep`. Rev-list also supports side counts and revision stdin.
  Literal paths after `--` compare tree entries and follow a matching
  parent at merges. `--full-history` keeps traversing all parents.
* Log retains oneline, short, medium, full, fuller, raw, format and tformat,
  abbreviation, decoration, the log_date modes and custom object, identity,
  date and message fields. Added reference, basic email, `%m`, `%N` from
  refs/notes/commits, ASCII field widths and truncation, conditional spaces
  and newlines, nonterminal color suppression and NUL handling.
* Show handles commits, annotated tag headers, trees and binary-safe blob
  output. It defaults to input order and patches. Log and show use the
  existing in-process diff-tree command for root and single-parent commits.
  Supported modes include `-s`, `-p`, `--stat`, `--name-only`, `--name-status`,
  `--numstat`, `--shortstat`, `--summary`, `--raw` and `--full-diff`.
* Tag creates lightweight and annotated tags with `-a`, `-m` and `-F`
  including stdin. It uses commit_ident.resolve(...).ident, Repo.writeObject
  and refs.Transaction.prepare/commitAtomic with an expected old ID.
  It supports `-f`, `-d`, `--create-reflog`, list patterns, `-n`, refname,
  version:refname and creatordate sorting, `--points-at`, `--contains` and
  `--no-contains`. Deletion handles packed refs.
* Describe ranks reachable names by commit-set difference and supports
  `--tags`, `--all`, `--first-parent`, `--long`, `--abbrev`, `--dirty`,
  `--always`, `--match`, `--exclude`, `--exact-match` and basic `--contains`.
  Dirty checks use diff-index. Name-rev handles names, `--tags`, `--all`,
  `--name-only`, `--always` and `--annotate-stdin`. Shortlog groups authors
  from log or standard input and supports `-sne`, `-c`, `--committer`, basic
  `--format` and revision selectors.

## Differential evidence

The fixture at the start of tests/cases.d/history.sh makes a two-parent
merge with one file changed on each side, identical timestamps and tag v1
at the root. Each row gives a minimal command or sequence for that fixture.
The cases compare stdout, stderr, exit status and repository snapshots.
The tag tests additionally inspect stored objects and refs with Git.

| Case after history. | Reproduction | Correction |
| --- | --- | --- |
| parents | `rev-parse HEAD^@ HEAD^! HEAD^-2` | Emit parents in order and invert only the requested tips. |
| range | `rev-list --left-right --boundary HEAD^1...side` | Rev-parse prints the right endpoint first. The walk releases the left tip first on time ties. |
| glob | `rev-list --branches --not --tags` | Expand selectors under their respective namespaces. |
| filters | `rev-list --children --author-date-order HEAD` | Prepend children for the order Git uses. Apply grep and parent filters before counting. |
| paths | `log --oneline -- file` | Skip the merge and follow the parent with the same file. |
| tags | `tag -a v2 -m title -m body`, then `git cat-file tag v2` | Preserve tagger, paragraph breaks and trailing LF. Also check packed deletion and replacement. |
| tag-file | `tag -F msg release` with a comment and empty lines | Strip comments and collapse blank lines. Reject duplicates. |
| show | `show HEAD^`, `show HEAD:file`, `show HEAD^{tree}` | Print the correct object representation and commit patch. |
| diff | `log -p --format=%s -- file` | Separate nonempty patches from headers, suppress the extra blank line for oneline. |
| pretty | `log --format=reference`, `log -z --format=%N` | Format the subject and short date, preserve note bytes and separators. |
| describe | `describe --tags HEAD` | Count commits outside the ancestor tag, including merged history. |
| names | `git rev-parse v1 \| zigit name-rev --tags --annotate-stdin` | Preserve input and annotate known IDs. |
| shortlog | `git log HEAD \| zigit shortlog -se` | Group identities and right-align counts. |
| select | `show -s --format=%s HEAD~2 HEAD` after a newer commit | Preserve argument order before inserting the first queue item. |
| fields | `log --format='%<(10,trunc)%s' HEAD^` | Truncate and pad by byte width. Also exercise hidden refs and negated verification. |
| lock | Touch .git/refs/tags/test.lock, run `tag test`, move the lock and retry | Preserve a competing lock and permit a clean retry. This case suppresses contention diagnostics. |

An intermediate regression in `f3.log.all` reordered equal-time tips on
detached HEAD. Reproduce by detaching at HEAD^, committing an empty change
and running `log --all --decorate --oneline` with a tied timestamp. The
queue now inserts detached HEAD after the listed refs, restoring F3 behavior.

The negative control used `git archive 14d7dda` extracted into
`.zig-cache/before`, then `zig build` there and
`bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^history\.'`.
The corresponding Debug command used zig-out/bin/zigit. Scratch directories,
TMPDIR and the Zig global cache stayed under .zig-cache.

```
Baseline
pass=0 fail=16 known=0
F8 Debug
pass=16 fail=0 known=0
```

Ptrace returned EPERM. The fault gate used tests/refsfaults_inject.py.
In a separate repository with one commit I also ran the same injector
with REF_TRACE set, targeting `zigit tag release`. Both
`writev:when=1:error=ENOSPC` and `renameat:when=1:error=EIO` hit the
intended syscall. Each failure left no ref or lock. Retrying created the
HEAD tag and Git fsck --strict succeeded after deletion.

## Open differences

* No patch equivalence, cherry marking, graph renderer, bisect, object
  enumeration, grafts, reflog walks or upstream tracking. Those require
  additional graph, patch, config or object traversal work. Combined
  rev-parse plumbing and set options, invalid expressions, symbolic
  peeling, advanced hideRefs policies and usage diagnostics remain partial.
* Path pruning compares object IDs. Mode-only changes, pathspec magic,
  implicit paths, rename following, parent rewriting, merge simplification,
  dropped paths with ancestry constraints and combined merge diffs remain
  incomplete. Boundary ordering and filtered child lists can differ.
* Dates cover raw epochs and UTC calendar inputs. Relative cutoffs, full
  strftime, PCRE, locale folding and complete BRE syntax are missing.
  Pretty output lacks terminal color, display-cell accounting, trailers,
  wrapping, extended note selection and MIME encoding. Some mixed show
  object sequences and format/diff separator combinations can differ.
* Tag signing, editors, column output, tag format atoms, configured suffix
  ordering and nested-tag advice are outside this implementation. Multiple
  deletions publish separately. A failed annotation can leave a complete
  unreachable object as with other object writers. No journal is added.
* Describe and name-rev retain commit graphs in the command arena. Repeated
  set differences may be expensive. Large candidate sets, tag tie-breaking,
  blob provenance, submodules and long-name parsing remain partial.
  Shortlog lacks mailmap, wrapping, multiple groups and full stdin parsing.

The first full upstream pass exposed a stack overflow in t7004.199.
Reproduce with the tag suite's packed history and
`(ulimit -s 128 && zigit tag --contains HEAD)`. The backtrace reached
std.sort.block through refs.Store.list. The ref map already guarantees
unique names, and the tag comparator breaks ties by name. Both sorts now
use mem.sortUnstable to avoid block sort's large stack buffer. Tag
containment propagates both predicates through one reverse topological
walk shared across all tag tips. A separate check with two packed tags
and the same stack limit matched Git five consecutive times. The baseline
rejected tag on every attempt.

## Verification

The wrapper dispatches log, rev-list, rev-parse, tag, describe, name-rev,
show and shortlog in the history suites. It translates a leading single
`-c` into the command config environment. Other command names, including
fixture setup, use built Git. Compound global options may bypass the
wrapper. Totals include setup and cleanup. I tried the older history
suites without their existing exclusions and restored coverage where
possible. The per-test manifest includes expected upstream failures,
missing prerequisites and fixtures that depend on skipped setup.

Debug identity detection tries a hostname lookup. The sandbox denies a
socket call and Zig's Debug runtime adds an unexpected errno stack trace
to stderr. The same three cases failed on the baseline
(`f3.commit.missing-ident`, `f3.commit.implicit-committer` and
`f3.commit.implicit-author`). The request for an unrestricted differential
run was rejected. ReleaseFast omits the runtime trace and runs the same
differential scripts. No implicit identity code or tests were changed.


The four known differential cases are the existing corrupt object cases
for declared size, trailing garbage, trailing zlib data and a mismatched hash.
The full differential run below used ReleaseFast. Unit, fault and upstream
runs used Debug.

```
zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success

zig build diff -Doptimize=ReleaseFast --summary all
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=865 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success

ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all
faults: pass=221 fail=0
Build Summary: 3/3 steps succeeded
faults success

zig build upstream --summary all
Build Summary: 3/3 steps succeeded
upstream success
```

The table sums Git test-lib counters printed by the final runner. The history
subtotal includes the four extended F3 suites.

| Suite | Passed | Failed | Skipped |
| --- | ---: | ---: | ---: |
| t4202-log | 40 | 0 | 106 |
| t4205-log-pretty-formats | 45 | 0 | 79 |
| t6000-rev-list-misc | 3 | 0 | 15 |
| t6006-rev-list-format | 53 | 0 | 27 |
| t6003-rev-list-topo-order | 36 | 0 | 0 |
| t6005-rev-list-count | 6 | 0 | 0 |
| t6009-rev-list-parent | 14 | 0 | 0 |
| t6012-rev-list-simplify | 18 | 0 | 24 |
| t6018-rev-list-glob | 91 | 0 | 4 |
| t6019-rev-list-ancestry-path | 16 | 0 | 2 |
| t6101-rev-parse-parents | 37 | 0 | 1 |
| t6120-describe | 80 | 0 | 12 |
| t7004-tag | 126 | 0 | 92 |
| t1507-rev-parse-upstream | 9 | 0 | 20 |
| t4201-shortlog | 12 | 0 | 18 |
| History suites | 586 | 0 | 400 |
| Full runner | 3180 | 0 | 1936 |
