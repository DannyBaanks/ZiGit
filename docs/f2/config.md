# F2 config

Tested on Linux with Zig 0.16.0 and Git 2.43.0. The format references were
`Documentation/config.txt` and `Documentation/git-config.txt` in the local
v2.43.0 distribution. ZiGit uses Zig code for parsing, matching and editing.
Only the tests use Git as an oracle.

## Scope

* `src/config.zig` parses the BOM, section headers, quoted subsections,
  legacy dotted headers, key names, bare flags, empty strings, quoted text,
  escapes, continuations and comments. It retains physical spans and line
  numbers. The repository format reader uses the same parser. The
  `Ctx.openRepo` error switch has one new arm for bad config diagnostics.
* `config KEY`, `--get`, `--get-all`, `--get-regexp`, `--list/-l`,
  `--name-only`, `--null/-z`, `--show-origin`, `--show-scope` and
  `--default` are implemented. Git 2.43.0 returns the last match for
  `--get`, including when there are multiple values. A missing key returns
  1. Invalid writes return 1 or 2 depending on the key error. Multiple
  matches for a single edit and missing unsets return 5. Invalid patterns
  return 6. A malformed file normally produces a fatal error with status 128.
* Types include `--type=bool|int|bool-or-int|path`, their legacy flags and
  `--no-type`. Integers accept signs, base prefixes and binary k/m/g
  multipliers. Numeric bool and mixed conversion use the narrower range
  observed in Git. Path reads expand home directories. Writes preserve tildes.
* Default reads visit system, XDG, home, local, enabled main worktree
  config and environment pairs in order. Explicit selection supports
  `--system`, `--global`, `--local`, `--worktree`, `--file/-f` including
  stdin, `GIT_CONFIG`, `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`,
  `GIT_CONFIG_NOSYSTEM` and `GIT_CONFIG_COUNT` key/value pairs.
  Explicit `--global` selects the home file when both global files exist.
  Includes expand in place by default for combined reads. A selected
  file or scope requires `--includes`. `--no-includes` suppresses expansion.
  Relative paths resolve against the including file. Recursion stops at
  Git's depth limit.
* `config KEY VALUE`, `--add`, `--unset`, `--unset-all`, `--replace-all`,
  `--rename-section` and `--remove-section` edit the selected file or
  local config. Filters support extended regexes, leading `!` and
  `--fixed-value`. The matcher uses a byte-oriented NFA with anchors,
  classes, ranges, grouping, alternation and repetition including intervals.
* The writer resolves symlinks, exclusively creates `<target>.lock`, reads
  the target under lock, preserves permissions, copies unchanged byte
  ranges, writes the replacement and renames it. Errors unwind through
  lock cleanup. An existing lock is never deleted by a losing writer.

## Results

`zig build test --summary all`

```text
Build Summary: 3/3 steps succeeded; 19/19 tests passed
test success
+- run test 19 pass (19 total) 1s MaxRSS:6M
   +- compile test Debug native cached 8ms MaxRSS:36M

```

`zig build diff`

```text
git: git version 2.43.0  zigit: zigit version 0.0.1
pass=200 fail=0 known=4
```

`zig build faults` with the seccomp injector described below

```text
faults: pass=29 fail=0
```

`zig build upstream`

```text
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
t1300-config: 161 passed, 0 failed, 58 skipped
```

Upstream total 238 passed, 0 failed, 274 skipped. The Git-only check
of t1300 reported `t1300-config: 219 passed, 0 failed, 0 skipped`.
The initial unfiltered wrapper run reported
`t1300-config: 194 passed, 25 failed, 0 skipped`. That run included
commands routed to built Git, plus negative assertions for unsupported
options. The final manifest excludes those tests. Each excluded ID has
a reason in [skips.txt](../../tests/upstream/skips.txt). t1308 directly
exercises `test-tool config` and configset internals, so it was excluded.

## Differential evidence

[config.sh](../../tests/cases.d/config.sh) adds 72 cases, 71 exact and
one exit-mode invalid usage case. It covers repository opening, syntax
and line diagnostics, type limits, file and stdin reads, scope precedence,
include order and cycles, filters, formatting, lock contention, symlinks,
section edits, duplicate keys, replacement position and failure cleanup.
External files are printed for byte comparison. The shared harness also
compares repository state. The four pre-existing known differences are
in object handling.

A scratch build from `git archive 2e6d949` and the final executable ran
the same `bash tests/diff.sh BINARY '^config\.'` selection.

```text
pass=0 fail=72 known=0
pass=72 fail=0 known=0
```

### Fixed differences

Use a fresh `git init -q` repository for each row. In the examples
`G` names the binary under test. The baseline rejected the entire
`config` command. The last rows also failed against the first writer
implementation before the follow-up fixes.

| Reproduction | Git behavior now matched |
| --- | --- |
| `printf '[broken\n' >>.git/config && "$G" hash-object -w --stdin </dev/null` | Reports the physical line, exits 128 and writes no object. The baseline stored a blob. |
| In a SHA-256 repository, append `[Extensions] objectFormat = sha\` followed by `256` on the next line, then run `"$G" hash-object -w --stdin </dev/null` | Reads the continued algorithm name. The baseline rejected the extension. |
| `printf '[s]\nk=1\nk=2\n' >f && "$G" config -f f --get s.k` | Prints 2 and exits 0. |
| `printf '[s]\na\nb=\n' >f && "$G" config -f f -zl` | Bare keys omit the delimiter. An explicit empty value still has a delimiter. |
| `printf '[s]\na=2g\n' >f && "$G" config -f f --int s.a` | Prints 2147483648. The mixed type reports out of range. |
| `printf '[s]\na=x\nb=z\na=y\n' >f && "$G" config -f f --replace-all s.a v` | Keeps b and writes a single tab-indented assignment at the last matching position. |
| `printf '[x]\ny=aa\n' >f && "$G" config -f f --get-all x.y '^a{2,3}$'` | Matches aa. The first matcher treated braces literally. |
| `"$G" config --get-regexp 'x{3,2}'` | Rejects inverted bounds with exit 6. |
| In a bare repository run `"$G" config --local --show-origin -l` | Prints `file:config` instead of an absolute name. |
| `printf '[s] # keep\n' >f && "$G" config -f f s.a v` | Inserts after the closing bracket and moves the comment below the new assignment. |
| `printf '[include]\npath\n' >f && "$G" config -f f --includes -l` | Reports the missing value before the bad line. |
| `GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=x.y GIT_CONFIG_VALUE_0=one "$G" config --get-all x.y '^two'` | Filters the environment entry and returns 1. |
| `git config core.repositoryformatversion 1 && git config extensions.worktreeconfig true && "$G" config --worktree foo.bar abc` | Writes config.worktree, leaving config intact. |
| `"$G" config --show-origin x.y no` | Rejects the request before mutation with exit 129. Usage text remains abbreviated. |

## Fault reproduction

The sandbox blocks `PTRACE_TRACEME`. Automatic approval rejected an
unrestricted run. The default strace run therefore could not validate
fault handling here. The optional injector runs the same assertions
using an additional Linux seccomp filter on the child. It returns the
specified errno for the selected system calls. For the temporary file
case it selects openat by O_TMPFILE flags. No production dependency was
added. The two new cases require exit 4, unchanged original bytes, no
lock, and an exact Git match after retry. The baseline produced

```text
faults: pass=27 fail=2
  config/write,writev,pwrite64,pwritev:error=ENOSPC
  config/rename,renameat,renameat2:error=EIO
```

To reproduce on Linux with Python 3 and libseccomp, save the following
as `.zig-cache/deny.py`, make it executable and run
`ZIGIT_FAULT_INJECTOR="$PWD/.zig-cache/deny.py" zig build faults`.
On a host with ptrace, plain `zig build faults` uses strace as before.

```python
#!/usr/bin/env python3
# Only restrict syscalls in this process and its exec'd ZiGit.
import ctypes as ct,os,sys,errno
lib=ct.CDLL("libseccomp.so.2")
lib.seccomp_init.restype=ct.c_void_p
ctx=ct.c_void_p(lib.seccomp_init(0x7fff0000))
class Cmp(ct.Structure):
 _fields_=[("index",ct.c_uint),("op",ct.c_uint),("mask",ct.c_uint64),("want",ct.c_uint64)]
names,err=sys.argv[1].split(":error=")
for name in names.split(","):
 match=None
 if name=="TMPFILE":
  name="openat"
  match=ct.byref(Cmp(2,7,os.O_TMPFILE,os.O_TMPFILE))
 num=lib.seccomp_syscall_resolve_name(name.encode())
 assert num>=0
 assert lib.seccomp_rule_add_array(ctx,0x50000+getattr(errno,err),num,int(match!=None),match)==0
assert lib.seccomp_load(ctx)==0
os.execv(sys.argv[2],sys.argv[2:])
```

## Open differences and boundaries

* Conditional includes need repository-aware globbing and, for
  `hasconfig`, lookahead with restrictions on included remote URLs.
  Only unconditional `include.path` is implemented.
* The matcher does not implement backreferences, locale-sensitive
  collation or all GNU regex extensions. Nesting and interval expansion
  are bounded. The tests run in the C locale.
* Leading `git -c`, `--config-env`, `GIT_CONFIG_PARAMETERS`, aliases,
  editor invocation, URL matching, blob sources, expiry dates and color
  conversion are outside this command subset. Skips avoid credit for
  commands the wrapper would delegate to built Git.
* Worktree support is limited to the main repository. Linked-worktree
  gitfiles, full Git discovery and shared-repository permission policy
  are outside the parser. Other commands still read their own local
  config through the repository API. They do not inherit the CLI's full
  scope stack. Named-user expansion uses the local passwd file.
* Option misuse has shorter usage text. Unusual filesystem failures,
  malformed global config combined with explicit file selection and
  noncanonical headers have incomplete diagnostic parity. Atomic rename
  protects readers from partial files. Crash recovery and power-loss
  durability are untested.
