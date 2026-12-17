# F4 diff

Tested with Zig 0.16.0 and Git 2.43.0 on Linux. The reference manuals were
`Documentation/git-diff*.txt`, `diff-options.txt` and `diff-format.txt` from
the local v2.43.0 distribution. Only the test harness runs Git. ZiGit
computes the matches, file pairs and output in Zig.

## Scope

| Command | Comparisons |
| --- | --- |
| `diff` | Index to tracked working files, `--cached` / `--staged` against HEAD or another tree (including an unborn HEAD), one revision to working files, two revisions or `a..b` with HEAD defaults. Explicit `--no-index` takes two file operands, including symlinks, `/dev/null` and a single stdin operand. |
| `diff-tree` | Two trees, or one commit against its parent. Suppresses merges by default. Supports `--root`, `-r`, `-t`, `--no-commit-id`, and basic `--stdin` for commit IDs and pairs of tree IDs. |
| `diff-index` | Tree to tracked working files or `--cached` to index. `-m` uses staged entries for missing files. |
| `diff-files` | Index to working files. Includes the observed Git 2.43 behavior of `-q`. |

* [diff.zig](../../src/diff.zig) builds a line script with a bidirectional
  Myers search, common edge trimming, frequency filtering, expensive-search
  cutoffs and two passes of edit alignment. Indentation and blank-line
  scoring are on by default. `--minimal` disables the search shortcuts.
  [diff_anchors.zig](../../src/diff_anchors.zig) implements `--patience` and
  `--histogram` with Myers fallback. Also accepts `--diff-algorithm=`,
  `--[no-]indent-heuristic`, `-w`, `-b`, `--ignore-all-space`,
  `--ignore-space-change`, `--ignore-space-at-eol` and `--ignore-cr-at-eol`.
* [cmd_diff.zig](../../src/cmd_diff.zig) resolves revisions and merges
  ordered tree, index and worktree snapshots. Supports literal paths,
  directory prefixes, `--`, `-R`, `--exit-code` and `--quiet`. Plain
  porcelain defaults to patches, plumbing to raw records. A changed
  worktree entry has a computed hash for patches and zeroes for raw
  output. The commands never write the index or object store.
* [diff_output.zig](../../src/diff_output.zig) handles `--raw`,
  `--name-only`, `--name-status`, `-z`, `-p`, `-u`, `--patch`,
  `--patch-with-raw`, `-s`, `--no-patch`, `-U<n>`, `--unified[=<n>]`,
  `--inter-hunk-context=`, `--abbrev[=<n>]`, `--no-abbrev`, `--full-index`,
  `--no-prefix`, `--default-prefix`, `--src-prefix=` and `--dst-prefix=`.
  This includes default function labels, missing final newline markers,
  mode and file type changes, creations and deletions, binary notices
  (NUL in the first 8000 bytes), `-a` and `--text`.
* [diff_stat.zig](../../src/diff_stat.zig) implements `--stat[=<width>[,<name-width>[,<count>]]]`,
  separate stat width, name width, graph width and count options,
  `--patch-with-stat`, `--numstat`, `--shortstat`, `--summary` and
  `--compact-summary`. Porcelain reads COLUMNS. Plumbing defaults to 80.
* [diff_rename.zig](../../src/diff_rename.zig) handles `-M`, `-C`,
  `--find-renames`, `--find-copies`, `--find-copies-harder`,
  `--no-renames`, `--[no-]rename-empty` and basic `-l` limits.
  Porcelain enables renames by default. Exact matches use object IDs.
  Inexact matching compares the byte counts of shared newline-delimited
  or 64-byte spans and prefers unique, sufficiently similar basenames.
  Tests cover percentages and fractional thresholds, multiple destinations
  for one source and compact path display.
* Configuration uses the existing local `Config.get` reader. Settings
  include core filemode, symlinks, quotePath and abbrev, plus diff context,
  algorithm, indentation, prefixes, stat widths and rename policy.
  The only shared source changes are dispatch in `main.zig` and visibility
  of `State`, `normalize`, `stat`, `content` and `quoted` in `cmd_index.zig`.
  The command reuses the loose object reader, tree iterator, refs resolver
  and peeling, index decoder and file metadata helpers.

## Differential evidence

[diff.sh](../../tests/cases.d/diff.sh) contains 105 exact cases. They
compare output bytes, stderr, exit status and the harness repository
snapshot. Git creates the histories. Cases cover the comparisons and
formats above, SHA-1 and SHA-256, an alternate index, intent-to-add,
skip-worktree and assume-unchanged, invalid revisions, executable and
symlink transitions, quoted paths, long names and narrow terminal widths.

Negative control built from `git archive 633fbaa` under
`.zig-cache/before`. The original binary rejected all four commands.
The same selection ran before and after the changes.

```text
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^diff\.'
pass=0 fail=105 known=0
bash tests/diff.sh zig-out/bin/zigit '^diff\.'
pass=105 fail=0 known=0
```

[diff_random.py](../../tests/diff_random.py) compares complete no-index
patches, stderr and return codes. The default workload combines repeated
lines, tabs, blank lines, mixed indentation, missing final newlines, local
edits and independent rewrites. It varies context and hunk joining.
Run from the clone with TMPDIR and ZIG_GLOBAL_CACHE_DIR under .zig-cache.

```sh
python3 tests/diff_random.py zig-out/bin/zigit 1000
for mode in minimal patience histogram
do
    python3 tests/diff_random.py zig-out/bin/zigit 300 --algorithm "$mode"
done
python3 tests/diff_random.py zig-out/bin/zigit 12 --large --seed 0
```

```text
myers seed=43 pass=1000 fail=0
minimal seed=43 pass=300 fail=0
patience seed=43 pass=300 fail=0
histogram seed=43 pass=300 fail=0
myers seed=0 pass=12 fail=0
```

The same generator commands with the archived baseline binary yielded

```text
myers seed=43 pass=0 fail=1000
minimal seed=43 pass=0 fail=300
patience seed=43 pass=0 fail=300
histogram seed=43 pass=0 fail=300
myers seed=0 pass=0 fail=12
```

### Corrections found by comparison

Run shell examples independently with a fresh Git repository and identity,
using Git and then ZiGit as `$G`. Only the final query uses `$G`.

| Reproduction | Corrected behavior |
| --- | --- |
| `python3 tests/diff_random.py zig-out/bin/zigit 12 --large --seed 0` | The original cutoff differed on all 12 pairs. Preserve the first best diagonal per direction, favor backward ties and complete the selected side with an exact search. |
| `touch a && git add a && rm a && $G diff-files -q` | Still lists a deletion in Git 2.43.0. |
| `echo x >a && git add a && git commit -qm one && chmod +x a && git add a && chmod -x a && $G diff-index --raw -p HEAD` | Raw shows a tentative modification even when the content and mode match the tree. No patch follows the separator. |
| `echo x >a && git add a && touch -t 200001010000 a && $G diff-files` | Exposes the stale stat entry. Porcelain filters this content-equal pair. |
| `echo x >a && git add a && rm a && ln -s x a && $G diff --compact-summary` | A switch to a symlink carries the mode +l suffix. |
| `echo a >a && echo b >b && $G diff --no-index --full-index a b` inside `git init --object-format=sha256` | Both computed IDs use the surrounding repository's hash format. |
| `echo a >a && echo b \| $G diff --no-index a -` | The stdin side displays a zero ID. |
| `echo a >a && git add a && GIT_PRINT_SHA1_ELLIPSIS=yes $G diff --raw --cached` | The upstream legacy format adds ellipses after short IDs. |
| `mkdir -p d/f/f && touch d/f/e && git add . && git commit -qm one && git mv d/f/e d/f/f/e && $G diff --cached --summary` | Allows a common slash to delimit both ends of an empty component in `d/f/{ => f}/e`. |
| `seq 30 >old && git add . && git commit -qm one && git mv old new && sed -i '5s/^/ /' new && git add new && $G diff -w -M --cached -p` | Preserves rename metadata and suppresses empty unified headers after whitespace filtering. |

## Gates

`zig build test --summary all` and the separately invoked
`zig test src/diff.zig` (the main test imports are unchanged)

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
test success
+- run test 19 pass (19 total) 1s MaxRSS:6M
   +- compile test Debug native success 424ms MaxRSS:150M

1/1 diff.test.slides insertion to blank boundary and preserves missing newline...OK
All 1 tests passed.
```

`zig build diff` retains the four existing object corruption cases.

```text
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=461 fail=0 known=4
```

The sandbox rejected PTRACE_TRACEME, so the fault gate used
`ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults`.

```text
refs: 85 ZiGit injections, 74 Git injections
faults: pass=116 fail=0
```

`zig build upstream`

```text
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
t4000-diff-format: 32 passed, 0 failed, 9 skipped
t4001-diff-rename: 14 passed, 0 failed, 8 skipped
t4002-diff-basic: 63 passed, 0 failed, 0 skipped
t4003-diff-rename-1: 7 passed, 0 failed, 0 skipped
t4013-diff-various: 53 passed, 0 failed, 166 skipped
t4015-diff-whitespace: 40 passed, 0 failed, 90 skipped
t4017-diff-retval: 16 passed, 0 failed, 9 skipped
t4033-diff-patience: 6 passed, 0 failed, 5 skipped
t4050-diff-histogram: 5 passed, 0 failed, 5 skipped
t4052-stat-output: 16 passed, 0 failed, 72 skipped
Upstream total: 872 passed, 0 failed, 639 skipped
Diff scripts: 252 passed, 0 failed, 364 skipped
```

The last two rows sum the individual script results. For the new t40
scripts the wrapper sends the four diff commands to ZiGit and uses built
Git for setup and supporting commands, including read-tree --reset.
Counts include upstream setup and cleanup. [skips.txt](../../tests/upstream/skips.txt)
gives one reason for each excluded ID. Exclusions include assertions
delegated to Git by a leading -c, unrelated history and format-patch
commands, negative tests for unsupported options and dependent fixtures.

## Remaining boundaries

* Loose objects only. No combined merge diffs, unmerged index stages,
  three-dot merge-base syntax, pretty log formats, blob-to-blob command
  syntax or full stdin parent rewriting. A single merge commit is
  suppressed by default. No pack reader was added in this area.
* Literal paths and directory prefixes only. No pathspec magic or
  wildcard expansion. Explicit no-index accepts two files. Directory
  traversal, automatic outside-repository fallback, and repeated stdin
  consumption across multiple output formats are outside this subset.
* No attribute drivers, textconv, CRLF filters, submodule worktree
  inspection, color, pickaxe, --check, directory statistics, regex or
  blank-line suppression, or whole-function expansion. Whitespace
  options combined with multiple output formats can differ from Git.
* No indent-placement mismatch remains in the recorded workloads.
  These tests do not establish parity for all inputs. Alternative
  algorithms fall back to Myers at recursion depth 128. Inexact rename
  comparison keeps actual span bytes, so collisions in Git's compact span
  hashes can produce different scores. Exhaustive copy-limit degradation,
  ambiguous duplicate sources and large candidate tie sets are incomplete.
* Stats use byte lengths for rendered names. Unquoted multibyte names
  can differ in terminal width. Worktree handling uses Linux metadata
  and reads tracked files into memory. The stat-cache comparison is
  approximate and never refreshes the index on disk. Large snapshots,
  large text comparisons and many similar rename candidates can be costly.
  Usage messages and malformed input diagnostics have partial parity.

## Delivery

Work started at `633fbaa` on `swarm/f4-diff`. The sandbox marks the
clone's .git read-only. The commits use a private copy at
`.zig-cache/git`, with the working files in this clone. The delivery
bundle is `.zig-cache/diff.bundle` for `swarm/f4-diff`. Nothing was pushed.
