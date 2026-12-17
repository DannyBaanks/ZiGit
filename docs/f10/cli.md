# F10 CLI

Work started at `d758ff3` on `swarm/f10-cli` with Zig 0.16.0 and Git 2.43.0
on Linux. The checkout metadata was read-only. Commits use the private
copy in `.zig-cache/git` with a local worker identity. The transfer file
is `.zig-cache/cli.bundle`. No push.

## Scope

- `cmd_cli.zig` processes repeated `-C`, `-c`, `--config-env`, git and work
  tree paths, bare mode, pager switches (no pager), namespace environment,
  version and exec path. It dispatches builtins first, then resolves recursive
  aliases with quote and escape handling and cycle diagnostics. A leading
  bang runs the configured shell text in /bin/sh with argument forwarding,
  a repository root and GIT_PREFIX for ordinary worktrees. The implementation
  uses no Git subprocess as a backend. User shell aliases can run arbitrary
  commands just as with Git.
- `cli_discovery.zig` checks Linux ownership of discovered paths, including
  the gitfile, with root/SUDO_UID and protected safe.directory entries.
  It handles ceiling lists, symlink resolution, the empty list element and
  device boundaries. Explicit GIT_DIR bypasses discovery. The existing
  common-directory implementation handles shared refs and objects.
- `cli_config.zig` quotes command parameters and reads both quoted forms
  of GIT_CONFIG_PARAMETERS after the existing count/key/value environment.
  The normal config loader handles relative includes and the maximum depth
  of ten. Conditions support gitdir, gitdir/i, onbranch, and a lookahead
  over ordinary configuration for hasconfig:remote.*.url. A URL-selected
  file cannot define another remote URL.
- `cli_help.zig` supplies common commands, short guides, usage, a builtin
  list, and suggestions for nearby spellings. Init has detailed short help.
- `cli_init.zig` adds default info/exclude, explicit empty and custom
  templates, GIT_TEMPLATE_DIR, init.templateDir, and shared config and
  initial permissions. Default templates have no sample hooks. The existing
  init supports initial branches, separate directories, hash selection,
  reinitialization and bare repositories. Linked reinit uses the common dir.
- `remote.zig` lists remotes, handles add with -f, repeated -t, -m, tag and
  mirror flags, get-url and set-url with push, add, delete, all and URL
  pattern selection as applicable, rename, remove/rm, local show and show -n,
  set-head and prune including dry run for conventional tracking branches.
  `remote_config.zig` stages edits in memory, then checks the snapshot under
  config.lock and publishes with the existing index lock. Ref writes use
  refs.Transaction. Local fetch uses F7.
- `cli_pull.zig` fetches, reopens the repository, reads the merge candidate
  and computes ancestry with F5. It handles single-head fast-forward,
  --ff-only, --ff, --no-ff, --rebase, --no-rebase, pull.ff, pull.rebase,
  branch rebase preferences, branch.remote and branch.merge, quiet mode,
  and selected merge/fetch flags. It delegates integration to F5, including
  conflict state. `cli_tracking.zig` adds branch -u/--set-upstream-to,
  checkout -b --track and single-branch push -u.

## Shared files

- `src/main.zig` has the argument and alias loop, a dispatch helper,
  remote, pull and tracking routes, explicit GIT_DIR errors, and the Zig
  standard option disabling unexpected errno debug traces. This last
  setting applies to handled platform errors throughout the executable.
- `repo.zig` accepts explicit gitfiles and GIT_COMMON_DIR and calls the
  discovery helpers. `cmd_refs.zig` adjusts existing repository location
  queries for work tree overrides. No new rev-parse options.
- `cmd_config.zig` integrates includes, command parameters and common
  config, and exports Filter. `ignore.zig` factors out its existing glob
  matcher so config patterns retain slash and double-star semantics.
- `cmd_init.zig` invokes the template, sharing and common-dir logic.
  `cmd_transport.zig` exposes localPath. `cmd_merge.zig` exposes the
  divergence advice and honors GIT_REFLOG_ACTION. `sequencer_rebase.zig`
  honors the same action for start, pick and return-to-branch HEAD entries.
- Only `tests/cases.d/cli.sh` adds differential cases. Upstream routing
  and skips live in `tests/upstream/run.sh` and `tests/upstream/skips.txt`.

## Differential evidence and reproductions

The baseline was archived with `git archive d758ff3` into
`.zig-cache/before` and built there. Run the same filter with either
binary from the clone root.

```sh
export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global" TMPDIR="$PWD/.zig-cache/tmp"
bash tests/diff.sh .zig-cache/before/zig-out/bin/zigit '^cli\.'
bash tests/diff.sh zig-out/bin/zigit '^cli\.'
```

BASE gave `pass=0 fail=64 known=0`. The CLI file has 62 exact cases
and two exit-mode cases (remote-fetch and pull-multi). Exit mode compares
stdout, exit status, state and the presence of stderr. Fetch progress
details differ. Cases that transfer packs use Git repack -adqF on both
sides to normalize compression after checking results. The harness compares
file lists and HEAD and config contents. Cases additionally inspect branch
targets, history, reflogs, permissions, and template contents.

Minimal examples, each in a fresh directory with the test identity set.
Replace git with zigit for the command under test. The case file contains
the complete fixtures.

| Cases | Reproduction and correction |
|---|---|
| chdir, badpath, git-dir, worktree, common | `git -C r -C sub rev-parse --show-prefix` after creating r/sub. Resolve each change in order and interpret environment paths there. |
| unknown, typo, version, execpath | `git --unknown` exits 129. `git statsu` suggests status and exits 1. Global version prints the compatibility version. |
| config, parameters, config-env-missing | `V="a b!" git -c x.y=one --config-env=x.y=V config --get-all x.y` preserves both values and order. |
| alias, shell, loop, self, alias-quote | `git -c alias.a=b -c alias.b=a a` reports the expansion chain. From sub/, a shell alias sees the root and prefix sub/. |
| help-init, help-list | `git init -h` writes usage on stdout and exits 129. |
| ceiling, safe, trusted, gitfile-env | `GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git status --short` rejects local safe.directory. A protected command-line exception for the root works. Ceilings handle trailing slashes and gitfiles resolve relative to their own directory. |
| include-* | `git config includeIf.onbranch:feat/.path extra` on feat/x reads .git/extra. URL lookahead sees later remotes. Absolute includes from stdin and -c work. |
| init-* | `git init --shared=0660 shared` sets modes and reports shared initialization. `git init --template= blank` omits description. Reinitializing a linked worktree restores common info/exclude. |
| remote-add, list, mirror, urls, delete-last | `git remote add -m main -t dev origin here` writes a fetch mapping and symref. `git remote set-url --delete origin here` refuses to delete the last fetch URL. |
| remote-missing, duplicate, lock | `git remote remove absent` exits 2. Duplicate add exits 3. A pre-existing config.lock blocks add without partial edits. |
| remote-rename, remove, pushdefault | `git remote rename old new` updates fetch destinations, branch references and local push defaults. |
| remote-fetch, show, head, prune | `git remote add -f origin ../r` fetches local branches. `git remote set-head origin -a` uses remote HEAD and records remote set-head. Prune dry run leaves stale refs intact. |
| pull-ff, config, noff, rebase | `git pull -q --ff-only . main` from a branch behind main records the pull action. A divergent rebase uses the fetched commit ID as its start point. |
| pull-divergent, ff-refuse, invalid | `git pull -q --ff-only . main` on divergent tips refuses before ORIG_HEAD publication. An unspecified policy on divergent tips requires a choice. |
| pull-missing, multi | `git pull -q --rebase . main side` fetches before refusal. Missing local upstream leaves an empty FETCH_HEAD. |
| branch-local, branch-remote, branch-missing, checkout-track, push-track | `git branch -u origin/main`, `git checkout -b local --track origin/main`, and `git push -q -u origin side` set remote and merge keys after success. |
| Existing F3 implicit identity cases | Unset GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL and EMAIL and run `git commit --allow-empty -m msg`. The sandbox denies DNS sockets. BASE printed Zig's internal backtrace before the normal diagnostic. The three F3 identity controls gave `pass=0 fail=3 known=0` on BASE and `pass=3 fail=0 known=0` after the diagnostic change. |

## Upstream Git 2.43.0

The wrapper inspects a copy of argv and forwards global options unchanged.
It routes init and aliases in t0001, help and short usage in t0012,
the alias names in t0014, config in t1305, existing rev-parse discovery
queries in t1501/t1504, remote in t5505, and pull in t5520/t5521.
Git handles unrelated setup and verification. Counts include fixture tests.
The help loop tests the ZiGit builtin list. A TAP pass for short help
checks usage and status, not full manual text.

| Suite | Passed | Failed | Skipped |
|---|---:|---:|---:|
| t0001-init | 54 | 0 | 7 |
| t0012-help | 90 | 0 | 10 |
| t0014-alias | 3 | 0 | 1 |
| t1305-config-include | 31 | 0 | 2 |
| t1501-work-tree | 39 | 0 | 0 |
| t1504-ceiling-dirs | 44 | 0 | 0 |
| t5505-remote | 87 | 0 | 24 |
| t5520-pull | 36 | 0 | 36 |
| t5521-pull-options | 13 | 0 | 9 |
| CLI suites | 397 | 0 | 89 |

t0034-root-safe-directory skips the whole script unless
GIT_TEST_ALLOW_SUDO=YES. It produces zero TAP cases and is excluded from
the table. The runner uses an empty environment. No sudo was used.

## Open divergences

- Global parsing covers common forms. Help descriptions are abbreviated.
  Most subcommands get generic short usage. There is no manual viewer,
  completion catalogue, trace output, external subcommand search, or
  full weighted suggestion algorithm. Global --version/-v reports Git
  2.43.0 for compatibility. The version subcommand retains the project
  version. The exec path fallback assumes /usr/lib/git-core. Pager flags
  are accepted without pagination. Namespace is exported only.
- Discovery and ownership checks target Linux. Real sudo and cross-device
  mounts were untested. Explicit paths, bare layouts, linked worktrees,
  shell alias environments, special path quoting and filesystem errors
  have incomplete parity. Some older commands still read local config
  directly, so command overrides and includes do not reach every consumer.
  No --blob config. URL lookahead is for ordinary file-backed config.
- Templates copy regular files and directories only. No template symlink
  support or full template config merge. Shared permissions cover the
  initial core directories and HEAD/config. Umask handling, later writes,
  shared reinit, linked relocation and colored advice are incomplete.
- Local transport only. No remote update groups, set-branches, legacy
  migration, URL rewriting, or complete arbitrary refspec support.
  Prune is confined to conventional remote-tracking mappings. Remote show
  is limited to simple local branches and approximate push status.
  Multiple fetch mappings can be stored but F7 fetch uses a single
  configured mapping. No full progress, trace2 or dangling symref advice.
  Atomic writes are per file or ref transaction. A later failure can
  leave earlier complete writes, e.g. config before a ref commit.
- Pull integrates one head. No multi-remote or octopus integration,
  autostash, interactive rebase, fork-point recovery after upstream
  rewrite, patch equivalence, hook/signature/signoff options or full
  dirty/unborn handling. Fetch diagnostics, some precedence combinations
  and rebase continuation reflogs can differ. Tracking assumes ordinary
  refs/heads and refs/remotes layouts and explicit single-branch pushes.
- The existing fault gate covers underlying writers. It does not exhaust
  the new combined commands or provide crash durability guarantees.
