# F10 attributes and content filters

The worker branch is `swarm/f10-attr`, based on `d758ff3`. The sandbox marks
`.git` read-only. Commits use the private metadata copy in `.zig-cache/git`
and the handoff is `.zig-cache/attr.bundle`. Nothing was pushed.

The references were the local Git 2.43.0 manuals for gitattributes,
check-attr, hash-object and core configuration. Git is the test oracle.
ZiGit uses its own index, object store, revision resolver, configuration
and ignore glob implementation. Only configured drivers invoke a shell.

## Coverage

* `check-attr` accepts a single attribute followed by paths, multiple names
  before `--`, `-a` / `--all`, `--stdin`, `-z`, `--cached` and
  `--source[=]<tree-ish>`. Input and output support quoted paths and NUL
  framing. Tree selection also understands `GIT_ATTR_SOURCE`, `attr.tree`
  and the bare repository HEAD default.
* `src/attr.zig` caches sources per command. The common Git directory's
  `info/attributes` wins over nested and root `.gitattributes`, then
  `core.attributesFile` or the XDG / HOME default. Missing worktree files
  fall back to the index. Whole-tree transitions consult the destination
  index first. Local attribute files reject symlinks. Rules use the
  ignore matcher with case folding, basename and slash anchoring, and
  nonrecursive directory patterns. A leading unescaped `!` is diagnosed.
* Assignments distinguish set, unset, explicitly unspecified and string
  values. Only the winning set expands a macro. The iterative expansion
  handles cycles, the built-in `binary` and top-level `[attr]` definitions.
  Discovery order determines `--all` output.
* `src/convert.zig` cleans regular files for staging and content checks.
  It applies the clean driver, EOL normalization and ident collapse in
  that order. Checkout expands ident using the blob ID, applies EOL
  policy and then runs the smudge driver. It leaves symlink data alone.
  It supports `text`, `-text`, `text=auto`, `eol=lf|crlf`, legacy `crlf`,
  `core.autocrlf=true|input|false`, `core.eol` and `core.safecrlf`.
  Automatic conversion checks lone CR, NUL, control-byte density and
  existing indexed CRLF. `add --renormalize .` reprocesses tracked paths
  and bypasses that index safeguard.
* `src/cmd_attr.zig` handles check-attr and filtered hash-object arguments,
  including `--path`, `--no-filters`, `--stdin-paths`, `--stdin` and `-w`.
  Hash-only operations suppress EOL warnings. Stdin without a path stays raw.
* `src/convert_filter.zig` runs configured one-shot clean and smudge
  commands through `/bin/sh -c` in the repository root. It quotes `%f`,
  handles missing and failed required commands and discards output from
  failed optional filters. An anonymous Linux memfd supplies stdin, so
  a command can write before reading or ignore input without deadlock.
* Diff honors `diff`, `-diff`, `binary`, `diff.<driver>.binary` and basic
  `diff.<driver>.textconv`. Porcelain diff defaults to textconv, with
  `--textconv` and `--no-textconv` overrides. Patch IDs still identify
  the original blobs. Three-way content merges honor `-merge`,
  `merge=binary` and `merge=union`.

## Shared-file hooks

| File | Change |
| --- | --- |
| `src/main.zig` | Dispatch check-attr and hash-object. Expose cmdHashObject and hashOne for reuse. |
| `src/cmd_index.zig` | Store the per-command attributes pointer on State. Clean bytes in changed and processPath. Read effective config for update-index. These paths also serve status and commit -a. |
| `src/cmd_worktree.zig` | Use common config, parse renormalize, select tracked entries and clean the bytes in stage. |
| `src/cmd_checkout.zig` | Read effective config, select the destination index on full transitions and smudge regular files in materialize. Covers checkout-index, checkout, restore, reset --hard and switch. |
| `src/cmd_diff.zig` | Load effective config, clean working files and prepare per-change attributes and textconv before display. |
| `src/diff_output.zig`, `src/diff_stat.zig` | Share the binary override across patches, whitespace comparisons and statistics. |
| `src/merge.zig` | Select the existing binary conflict path or the existing merge-file union favor. |

Index updates and worktree writes continue through the existing lock and
atomic publication paths. Required-filter errors propagate through deferred
cleanup. Neither the attribute cache nor filters write metadata directly.

## Differential cases and reproductions

[The cases](../../tests/cases.d/attr.sh) use exact mode. In a fresh harness
directory, run the named suffix with `bash tests/diff.sh zig-out/bin/zigit
'^attr[.]SUFFIX$'`. The script supplies the fixtures. The following minimal
sequences describe the differences, with each row independent.

| Case suffixes | Reproduction and corrected behavior |
| --- | --- |
| states, macros | Put `* a` and `d/** !a` in the root file. Check `d/f` and `d/`. Set a macro expanding binary and override it later. Explicit unspecified blocks fallback and disabled macros do not expand. |
| stdin, invalid, bad-source | Pipe quoted and NUL paths to check-attr. Query `bad/name` or use `--source=no-such-tag`. Preserve path bytes, diagnostics and exit status. |
| sources, xdg | Stage `* a=staged`, overwrite it, query HEAD and the index, then remove the working file. A configured attributes file replaces the XDG default. |
| linked | Add a detached worktree, write `* x=shared` in common info/attributes and set core.autocrlf=input. Query and stage CRLF in the secondary worktree. The first config change also broke `checkout.linked-bare` by losing common core.bare. Using the common directory restored branch deletion from the detached worktree. |
| hash-paths | Hash CRLF via `--path=out.txt -w --stdin` under `*.txt text`. Compare `--no-filters`, quoted stdin paths and subdirectory paths. |
| eol, autocrlf, config-eol | Stage mixed endings under explicit LF, CRLF, binary and automatic policies. Remove and check out the files. Compare index IDs and worktree bytes, including NUL and lone CR. |
| safe, safe-lf, diff-warning | Set safecrlf=true with autocrlf=input and stage CRLF, or autocrlf=true and hash LF with -w. Writes fail without an index lock left behind. Diff warns and continues. |
| renormalize | Stage CRLF before adding `* text=auto`, edit and add, then run `add --renormalize .`. Only the last operation normalizes the previously CRLF blob. |
| ident, ident256 | Stage an expanded keyword and check out a collapsed keyword. Compare the embedded SHA-1 or SHA-256 ID with the stored blob. |
| commit-all, status, diff-clean | Under `* text`, touch an unchanged CRLF file, then edit and run diff or commit -a. Use normalized bytes and retain the worktree stat. |
| switch, deleted-rules | Switch between branches with different EOL rules. In particular remove `.gitattributes` and add a file under autocrlf=true. Loading the fallback before removal incorrectly reused the old rule in t0020.28. The destination view now loads after removals. |
| filters, filter-path, empty-filter | Configure tr or a header filter and round-trip a regular or empty file. Pass a name containing spaces, a quote and shell metacharacters through `%f` as one argument. |
| required, smudge-fail, optional | Configure a failing cleaner or omit a required smudger. Check the diagnostic, lock cleanup and unchanged index. An optional command that prints then exits 2 leaves the original bytes intact. |
| diff-binary, driver-binary, textconv | Mark plain text `-diff`, force NUL data to text or configure an uppercase viewer. Compare patches, stats and the explicit textconv override. |
| union, merge-binary | Edit the same line on two branches. Merge with union or binary and inspect file contents and index stages. |

## Boundaries

* No compiled-in system attributes path, working-tree-encoding conversion,
  attribute pathspecs or complete invalid-option help. The existing config
  and path resolution limits apply. Check-attr stdin uses a 64 KiB reader.
* No long-running process protocol or delayed checkout. When a process
  driver is configured, the one-shot fallback is suppressed and a required
  driver fails. Data is buffered in memory. Git allocation and mmap limits
  have no equivalent here. One-shot filters get seekable input. The number
  of filter calls may differ for racy entries or unchanged paths.
* One observed edge case remains. Set only `filter.x.required=true` with
  neither command defined, set `f filter=x`, remove a previously staged
  plain file and check it out. Git can stream the blob unchanged. ZiGit
  reports a missing smudge driver. The explicit clean-only driver case
  matches Git and is tested.
* Textconv uses Linux `/proc/self/fd/0` as the input filename. There is no
  persistent textconv cache, filename suffix emulation, external diff or
  custom merge driver protocol. Rename pairs use one driver. F5's existing
  multi-file rollback and merge limits still apply. No new log/show or
  cat-file options were added.

## Verification

Built the control with `git archive d758ff3 | tar xf - -C .zig-cache/before`
and `zig build` there. The environment used `TMPDIR=$PWD/.zig-cache/tmp`
and `ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-cache/global` from the clone root.
Running `bash tests/diff.sh` on each binary with the filter `^attr[.]`
produced the following results, BASE first.

```text
pass=0 fail=34 known=0
pass=34 fail=0 known=0
```

### Git 2.43.0 upstream tests

```text
t0003-attributes: 42 passed, 0 failed, 3 skipped
t0020-crlf: 36 passed, 0 failed, 0 skipped
t0021-conversion: 13 passed, 0 failed, 29 skipped
t0027-auto-crlf: 2600 passed, 0 failed, 0 skipped
t1007-hash-object: 40 passed, 0 failed, 0 skipped
```

The four new scripts total 2691 passed, 0 failed and 32 skipped.
Including t1007 gives 2731 passed, 0 failed and 32 skipped. Counts
include fixtures and checks performed by Git. All former t1007 skips
were removed.

The wrapper selects check-attr for t0003. The three conversion scripts
route hash-object, add, update-index, checkout, checkout-index, reset,
diff, diff-files, diff-index, diff-tree and status. Other commands
including fixture commits, read-tree, apply and ls-files --eol use built
Git. The wrapper translates a leading -c, --attr-source and the tested
git-dir/work-tree pair to environment settings. Those global CLI flags
are outside this worker. An initial routing bug let Git handle more
commands than intended. The counts above come from the corrected routing.

The skip manifest lists each reason. t0003 skips case-insensitive storage
and two expensive files. t0021.2 depends on blob-to-blob `diff --raw
--exit-code :test :test.i`, which F4 rejects. t0021.10 and .12 need
memory-limit or huge-input support. Tests .17 through .42 depend on
process filters or delayed checkout. t4031 was left out because its
attribute assertion depends on rewrite detection with `diff -B`, outside
the existing diff implementation.

### Repository gates

The initial Debug diff run exposed the linked-bare regression described
above. The linked-bare differential case passes after the fix. The
sandbox also denies the datagram socket used by the existing implicit
identity lookup. Zig Debug prints an unexpected-errno stack trace to
stderr in `f3.commit.missing-ident`, `f3.commit.implicit-committer` and
`f3.commit.implicit-author`. All three reproduced on archived BASE.
The unrestricted retry was denied. ReleaseSafe avoids Debug's extra
diagnostic and runs the same differential suite with no case exclusions.
The fault gate used the supplied per-occurrence seccomp injector.

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 23/23 tests passed
```

`zig build diff -Doptimize=ReleaseSafe --summary all`

```text
pass=932 fail=0 known=4
Build Summary: 3/3 steps succeeded
```

`ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py" zig build faults --summary all`

```text
faults: pass=250 fail=0
Build Summary: 3/3 steps succeeded
```

`zig build upstream --summary all`

```text
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
```

Adding the suite counters from this final run gives the following totals.

```text
96 suites: 6141 passed, 0 failed, 2058 skipped
```

The earlier build failed t3200.49, the same common-config regression as
checkout.linked-bare. The corrected run reports
`t3200-branch: 69 passed, 0 failed, 95 skipped`.
