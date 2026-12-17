# F11 export and auxiliary data

Base `4690324`, branch `swarm/f11-export`. The checkout's Git metadata is read-only in this sandbox. Commits live in the private copy at `.zig-cache/git`. The handoff is `.zig-cache/export.bundle` with that branch as its head.

## Command coverage

* `archive` walks a commit, tag, tree or subtree. It accepts `--format`, `-l`, `-v`, `-o` / `--output`, `--prefix`, `--mtime`, `--add-file`, `--add-virtual-file`, ordinary pathspecs, wildcards, glob and exclusions. It looks up committed attributes by default and supports `--worktree-attributes`, `export-ignore`, `export-subst` and the local checkout conversion path. Local paths, file URLs and configured local remotes use the existing transport path resolver and direct repository access. Remote requests restrict revisions to refs by default.
* Tar uses ustar headers, PAX paths, long link targets, extended times, commit comments, Git block padding and `tar.umask` including `user`. `get-tar-commit-id` reads the global header. `tgz` / `tar.gz` stream through a compression window or stored blocks. ZIP supports store and deflate, CRC32, DOS dates, UT timestamps, UTF-8 names, executable and symlink modes, archive comments and ZIP64 entry counts. Suffix inference and compression levels 0 through 9 are supported.
* `bundle create` writes v2 or v3 headers and a pack, with v3 object format selection for SHA-256. It handles named tips, `--all`, ranges, exclusions, `--stdin`, `--ignore-missing`, count limits and `--since`. `verify` checks the header and prerequisites. `list-heads` and `unbundle` accept exact name filters. Input and output can be files or `-`. Unbundle, clone, fetch and ls-remote share the bundle reader. Incoming thin packs are scanned on disk, completed with local bases when necessary and verified again before installation.
* `fast-import` reads blob, commit, tag, reset, mark, alias, original-oid, get-mark, ls, cat-blob, progress, checkpoint, feature, option and done. It handles counted and delimited data, inline blobs, first parents and merges, M/D/C/R changes and deleteall. Options include `--date-format=raw|rfc2822|now`, `--force`, `--quiet`, marks files and `--cat-blob-fd`. File access requested by the stream for marks requires `--allow-unsafe-features`. Checkpoints and completion use the streamed pack writer and transport installation transaction.
* `fast-export` walks commits parent first, emits file changes and marked objects, handles branch resets, annotated tags, ranges, `--all`, marks, `--show-original-ids`, `--full-tree`, `--no-data`, `--use-done-feature`, `--first-parent`, `--reference-excluded-parents`, `--progress`, simple refspecs, signed tag policies and limited reencoding.
* `replace` supports create, force, delete, pattern listing with short, medium and long formats, `--graft` and `--convert-graft-file`. Reads follow loose and packed replacement refs. `GIT_NO_REPLACE_OBJECTS`, `--no-replace-objects` and `core.useReplaceRefs=false` disable lookup. Object transport, maintenance, replace management and batch enumeration use original identities.
* `var` supports individual variables and `-l` with effective configuration, identities, editors, pager, branch, shell and attribute/config locations. `update-server-info` reuses maintenance output for peeled refs and pack names, skipping identical content unless forced.
* `commit-graph write` supports the default packed set, `--reachable`, `--stdin-packs`, `--stdin-commits`, `--append`, the repository's own `--object-dir`, generation versions 1 and 2 and single-file SHA-1 and SHA-256 graphs. The writer computes generation numbers and corrected dates in topological order, then assigns OID positions, extra edges and date overflow slots. `verify` checks the chunk table, object order and fanout, rebuilds records from repository commits, checks the graph data and verifies the digest. A missing graph is allowed.

## Shared changes

`src/main.zig` adds dispatch only. The new command module and all format implementations are in `src/cmd_export.zig` and `src/export*.zig`. Shared changes are limited to the following integration points.

| File under src | Change |
| --- | --- |
| cmd_log.zig | Expose the existing pretty-format expansion for substitution. |
| cmd_transport.zig | Route local bundle files through remote advertisement, clone, fetch and ls-remote. |
| pack_stream.zig | Optionally collect unresolved REF delta bases on a stalled scan. |
| pack_write.zig | Allow staged objects as the source of streamed pack entries. |
| repo.zig, cmd_cli.zig, plumbing_batch.zig | Load a replacement map, resolve reads centrally and select original-object operations. |
| commit_ident.zig | Let variable listing use non-strict identity discovery. Direct queries remain strict. |
| cmd_maint.zig | Expose the server-info writer and add unchanged-file checks. |

## Reproductions and fixes

Use Git 2.43.0 as the oracle, with UTC and the fixed author and committer dates from `tests/diff.sh`. The exact fixtures and commands live in `tests/cases.d/export.sh`. Unless stated otherwise, start with two commits on master, a side branch at the first commit, and a tracked file `dir/a`. Run each command once with Git and once with ZiGit in independent repositories.

| Minimal reproduction | Observed behavior now covered |
| --- | --- |
| Commit `dir/a export-ignore` with only that file below dir. Run `archive HEAD`. | Empty ancestor directories disappear. An explicit empty tree also produces valid tar padding. |
| Commit `version export-subst` with a `$Format:%H %an %s %h$` marker and change attributes locally. Run `archive HEAD` with and without `--worktree-attributes`. | The selected attribute source controls substitution. Describe expansion is limited to the first request. |
| Run `archive --prefix=one/ --add-file=dir/a --add-virtual-file=x:y --prefix=two/ HEAD`. | Added files retain the prefix in effect when parsed. Git 2.43 places the virtual file at x. |
| Configure `remote.test.url=.` and run `-C dir archive --remote=test HEAD`. | The remote archive starts at the repository root. |
| Run `archive --format=zip HEAD` on repeated text. | Compression uses a buffered writer even for the first entry. |
| Run `archive --format=tgz -0 --add-file=large HEAD` with 70,000 zero bytes in large. | Stored deflate blocks end at 40,960 bytes and an exact boundary needs an empty final block. |
| Create `b` with `bundle create b HEAD~..master`. Verify it from an empty repository with `bundle verify ../b`. | The header names the excluded boundary commit before the tip. Verification diagnoses the missing prerequisite. |
| Import a Git-generated incremental bundle after unbundling its base. Run `git verify-pack` on installed indexes. | Incoming REF deltas can refer to objects outside the pack. The completed pack gets a new count and checksum. |
| Pipe `git fast-export --all --use-done-feature` into `fast-import --quiet` in a bare repository. Compare refs and run `git fsck --strict`. | Imported marks, reset order and optional newlines between data and commands preserve object IDs. |
| Feed an empty commit with mark :2 followed immediately by `get-mark :2`. | The commit is finalized before the top-level query. A checkpoint also exposes the objects to later reads. |
| Import with `--date-format=rfc2822` and committer date `7 Apr 2005 15:27:00 -0700`. | A leading day of month is distinguished from a raw Unix timestamp. |
| Run `git replace HEAD HEAD~`, `git pack-refs --all`, then `log --format=%s` with and without `--no-replace-objects`. | Normal reads follow a packed replacement while bypass reads preserve the original history. |
| Put an unchanged parent line in `.git/info/grafts` and run `replace --convert-graft-file`. | Conversion ignores unchanged entries. An explicit identical graft still fails. |
| Use `GIT_EDITOR=vim var -l`, or `var GIT_CONFIG_SYSTEM` with `GIT_CONFIG_NOSYSTEM=1`. | Listing uses effective values. A disabled variable exits 1 with empty output. |
| Run `update-server-info` after creating an annotated tag and after `git repack -ad`. | Compare both info files, including the peeled tag and trailing empty line. |
| Write a graph with a three-parent commit, or a parent at Unix time 4147483646 and child at time 0. | Extra edge positions and corrected-date overflow bytes match Git. Appending one byte to a valid graph makes verify exit 2. |
| Set `TZ=America/Mexico_City` for `archive -0 --format=zip HEAD` and for a fast import with committer date `now`. | ZIP DOS time and the imported UTC offset follow local time. The ZIP UT field keeps Unix seconds. |

## Open divergences and scope

* The existing Zig deflater makes different match and Huffman choices from zlib. For example, compare `archive --format=tgz HEAD` and ZIP with a repetitive text file. The compressed bytes can differ even when the extracted bytes agree. Tests compare the stored formats directly and check compressed members by extraction and compression method. Large-file ZIP64 sizes and offsets, multi-gigabyte entries and external tar filters are outside this implementation. A blob and its conversion can occupy memory together. ZIP keeps its central directory in memory.
* Archive pathspec magic, approximate dates and pretty placeholders are limited to the implemented parsers. Local remote mode does not implement the upload-archive wire protocol, custom filter commands or remote extra files. Time zone conversion uses system TZif transitions with UTC fallback. POSIX TZ expressions and future recurrence rules are incomplete.
* Bundle creation emits self-contained deltas. The object count after Git fixes a thin pack can therefore differ, as in t6020.8. Filtered/promisor bundles, mirror or shallow clone options and a progress meter need additional transport support. Header lines and fast-import command lines are limited by 64 KiB reader buffers. Git's behavior on `bundle verify - <incremental.bundle` can differ from verification by filename. ZiGit uses the same prerequisite checks for both.
* Fast import streams the output pack but stages object data and tree snapshots in process memory. Arena allocations can persist across checkpoints. It writes a pack even for small imports, omits crash reports, pack-edge reports and statistics, and accepts some tuning options without changing packing policy. The command requires qualified refs, validates identities through the transport and rejects a non-fast-forward transaction as a unit. The N command, submodule mark rewriting and some unusual dates and names are unsupported.
* Fast export has no similarity-based copy/rename detection. Path filtering, tag rewriting, non-commit targets, nested annotated tags and general character set conversion are incomplete. Test interoperability through object IDs and refs. Pack byte identity is not claimed.
* Replacement editing is excluded. The map is a per-open snapshot. Signed grafts were not exercised without the upstream GPG prerequisite. Server info uses the existing pack traversal order, which can differ for multiple packs. Git variable defaults are for the Linux build.
* Graphs are auxiliary files only. Revision walks do not use them as a cache. Split chains, changed-path Bloom filter creation, alternate object stores and detailed progress output remain open. Verification rebuilds graph records in memory and ignores unknown optional chunks. Error wording, status codes for malformed inputs and usage text are incomplete across commands.

## Validation

The upstream wrapper routes the worker's commands to ZiGit. Git creates fixtures and runs the remaining commands, including independent readers of the generated files. For example, t5318 runs ZiGit's commit-graph subcommands, and Git's log, fsck and test helpers inspect the results. Script totals include setup and those checks. Each TAP skip is documented in `tests/upstream/skips.txt`.

```text
t5318-commit-graph: 106 passed, 0 failed, 2 skipped
t0007-git-var: 26 passed, 0 failed, 1 skipped
t6050-replace: 31 passed, 0 failed, 6 skipped
t9300-fast-import: 160 passed, 0 failed, 35 skipped
t9350-fast-export: 39 passed, 0 failed, 12 skipped
t5000-tar-tree: 69 passed, 0 failed, 18 skipped
t5001-archive-attr: 44 passed, 0 failed, 0 skipped
t5002-archive-attr-pattern: 19 passed, 0 failed, 0 skipped
t5003-archive-zip: 77 passed, 0 failed, 0 skipped
t5004-archive-corner-cases: 12 passed, 0 failed, 2 skipped
t5607-clone-bundle: 14 passed, 0 failed, 0 skipped
t6020-bundle-misc: 15 passed, 0 failed, 11 skipped
612 passed, 0 failed, 87 skipped
```

Fault tests extend the pack probes to bundle unbundle and fast-import, and compare replace-ref failures with Git. Pack call counts are per traced process and syscall. The sandbox lacks usable ptrace, so the local run used `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"` with seccomp. The new pack paths accounted for 22 passing injections. The isolated replace probe reported 3 ZiGit and 5 Git injections.

The 102 differential cases comprise 33 archive cases, 19 bundle cases, 17 stream cases, 12 replacement cases, 6 variable cases, 2 server-info cases and 13 graph cases. The fast-import clock check normalizes Unix seconds while retaining the offset. All cases use exact comparisons of the scripted output, diagnostics, exit status and the harness repository snapshot. The scripts explicitly read binary files, list refs and invoke Git validators where the snapshot alone cannot establish correctness.

The negative control used `git archive 4690324` extracted and built under `.zig-cache/before`. Both runs used the filter `^export\.` with `tests/diff.sh`. Logs are in `.zig-cache/negative.final` and `.zig-cache/area.final`.

| Binary | Differential result |
| --- | --- |
| Base | `pass=0 fail=102 known=0` |
| Worker | `pass=102 fail=0 known=0` |

### Final gates

All builds ran serially with `nice` and `-j1`. The following lines are from `zig build test --summary all`, `zig build diff`, `zig build faults` and the last script of `zig build upstream`, respectively.

```text
Build Summary: 3/3 steps succeeded; 23/23 tests passed
pass=1150 fail=0 known=4
faults: pass=296 fail=0
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
```

The upstream harness prints individual script summaries. Summing the TAP counts gives 7817 passed, 0 failed, 2101 skipped. The sudo-only t0034 script is separately skipped without TAP cases. The four known differential differences concern pre-existing checks on corrupt loose objects.
