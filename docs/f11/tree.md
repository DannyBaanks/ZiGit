# F11 working trees

Branch `swarm/f11-tree` starts at `4690324`. The sandbox protects the
original Git metadata, so the commits live in `.zig-cache/git`. The
handoff is `.zig-cache/tree.bundle`. Git 2.43.0 supplies fixtures and
the test oracle. The commands use Zig 0.16 and ZiGit libraries only.

## Commands and integration

* [cmd_wt.zig](../../src/cmd_wt.zig) implements worktree add with
  `-b/-B`, `-d/--detach`, `--no-checkout`, `--lock`, `--reason`,
  `--orphan`, `-f`, `-q`, tracking and remote guessing. It also handles
  list (normal, verbose, porcelain and NUL-delimited porcelain), lock,
  unlock, move, remove, repair and prune (`-n -v --expire`). Add builds
  the private directory, checks out the tree and writes the private
  index before publishing a new branch. Remove checks the reciprocal
  link, HEAD tree, index, tracked contents and untracked paths. A second
  force is needed for locked trees.
* [wt_files.zig](../../src/wt_files.zig) implements mv with `-f -k -n -v`,
  directory expansion, multiple sources, file/symlink replacement,
  case-only renames and sparse refusals. It preserves the staged blob
  when the file has local edits. Clean supports `-n -f -d -x -X -e -q`,
  `clean.requireForce`, literal paths, simple globs and nested repository
  protection until a second force.
* [grep.zig](../../src/grep.zig) searches worktree files, index blobs,
  revisions, untracked files and directories without a repository.
  Options include `-n -i -w -v -c -l -L -h -H -o -e -f -q -z -a -I`,
  grouping with `--and --or --not ( )`, `-A -B -C -m --max-depth`,
  `--column --heading --break --full-name` and default function context
  with `-p -W`. Config includes grep.lineNumber, grep.column,
  grep.patternType, grep.extendedRegexp and grep.fallbackToNoIndex.
  [grep_regex.zig](../../src/grep_regex.zig) translates BRE operators,
  uses the existing Zig config ERE compiler for classes, branches and
  repetition, then runs a separate leftmost-longest matcher with byte
  offsets. Fixed strings use a literal search. The limited Perl mode
  handles common ERE syntax plus escapes such as `\d` and byte hex
  escapes. There is no PCRE or libc dependency.
* [wt_sparse.zig](../../src/wt_sparse.zig) implements sparse-checkout
  init, set, add, list, disable and reapply. It supports cone and
  non-cone rules, stdin and skip-checks, preserves modified files with
  warnings and uses skip-worktree flags in a full index. Worktree add
  copies private config (filtering core.worktree and true core.bare)
  and sparse patterns.
* Shared edits are dispatch in main.zig, extension recognition in
  repo.zig, shared and private config discovery in cmd_config.zig and
  cmd_checkout.zig, operation-state checks in checkout_branch.zig and
  explicit target refusal in sequencer_rebase.zig. ignore.zig reads the
  common exclude file and falls back to a skipped .gitignore blob.
  Existing refs_worktree.zig handles private HEAD, refs/bisect,
  refs/worktree and refs/rewritten. The operation checks also inspect
  BISECT_START, both rebase head-name files and rebase-merge/update-refs.

## Reproductions and differential cases

[tree.sh](../../tests/cases.d/tree.sh) contains exact comparisons of
stdout, stderr, exit status and the harness snapshot. Cases also query
Git for index flags, worktree state and file contents. Start with a
repository on main with a committed file a unless specified otherwise.
The case names below omit the common `tree-` prefix.

| Cases | Reproduction and observed difference |
| --- | --- |
| config, noextension, copyconfig | Add wt, then run `git -C wt config foo.key shared`. The shared value belongs in the common config. `config --worktree` refuses multiple trees without the extension. With it, separate overrides and inheritance on add survive. |
| rebase, bisect | Add wt and run `git rebase main wt`. The refusal names the owner. Detach wt, write wt to BISECT_START and create BISECT_LOG. Switching to wt or forcing/deleting it still fails. |
| add-list, list-nul, reset-branch | `git worktree add -b feature linked`, `git worktree add -d --no-checkout --lock alt`, `git worktree list --porcelain -z`. Check private files, log records, annotations, record boundaries and branch reset. |
| occupied, orphan, invalid-head | `git worktree add second main` prints preparation before refusing. In an empty repo add infers orphan. After `git switch --orphan none` with other local branches, add instead warns about HEAD. |
| lock-reason, move, dirty | `git worktree lock --reason busy wt` writes a final newline. Unlock and move preserve discovery. Editing wt/a prevents ordinary removal. |
| prune, repair | Rename wt to moved externally. `git worktree prune -n` identifies the missing target. `git worktree repair moved` updates its backlink. |
| mv, mv-force, mv-skip, mv-exists | `git mv -n dir renamed` prints directory and child checks. Stage b, edit a and run `git mv -fv a b` to compare :b and disk. Missing sources with -k are skipped. Existing destinations need force. |
| mv-sparse, sparse-dest | Exclude x and try `git mv x/f f` or `git mv top x/new`. Both give sparse advice and exit 1. |
| clean, clean-force, clean-config, clean-nested | Compare `git clean -nd -e keep`, `-ndX` and `-fdx -e keep`. Check default force refusal and a false config. A nested repository survives a dry run and is removed by -ffd. |
| grep-source, grep-untracked, grep-noindex, grep-absent | Stage one edit, leave another unstaged and compare grep, --cached and HEAD. Add an ignored file and compare --untracked with --no-index. A miss exits 1. |
| grep-bre, grep-fixed, grep-expr, grep-perl | Compare `grep -Gno "\(foo\|bar\)\+"`, `-Eio` with intervals, literal parentheses, grouped negation and `-Po "\d+"`. |
| grep-context, grep-list, grep-config | Compare `grep -n -A1 -B1 -p foo`, -W, heading/break, file lists, counts, depth and configured extended patterns with line numbers. |
| sparse-cone, sparse-pattern, sparse-linked | With a/b, a/c and x, set a/b then add x and disable. Compare `git ls-files -t`, parent rules and actual files. Try non-cone /a/ with !/a/c/ and independent cones in a linked tree. |
| sparse-dirty, sparse-file | Edit x/f before narrowing to a. Reapply after restoring it. A tracked filename passed to cone set fails after enabling worktree config. |

Additional upstream fixes include handling a non-directory in place of
a linked tree during repair, preserving the broken main HEAD record in
porcelain, quoting only the path after a grep revision prefix and
matching Git 2.43's subsequent columns in `grep --column -o`.
