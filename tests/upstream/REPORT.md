# Git v2.43.0 upstream object tests

The source build and system oracle both report `git version 2.43.0`.
The verified SHA-256 of `git-2.43.0.tar.xz` is
`5446603e73d911781d259e565750dcd277a42836c8e392cac91cf137aa9b76ec`.

## Run

Use Zig 0.16.0 and a built Git v2.43.0 tree with its templates and
`t/helper/test-tool`. The default tree is `~/.cache/zigit-upstream/git-2.43.0`.

```sh
zig build upstream
# With another source directory
zig build upstream -- /path/to/git-2.43.0
# Or run an existing binary directly
zig build
tests/upstream/run.sh zig-out/bin/zigit "$HOME/.cache/zigit-upstream/git-2.43.0"
```

The runner uses Git's default SHA-1 test mode. It sets `GIT_TEST_INSTALLED`
to a temporary wrapper directory. The wrapper handles leading `-C` and routes
`init`, `hash-object`, `cat-file`, `mktree` and `commit-tree` to ZiGit regardless
of their options. The built Git handles other commands such as `update-index`,
`commit`, `replace` and `fsck`. Pass counts include upstream setup and cleanup.

The runner places repositories, logs and test results under `.zig-cache`
and removes them on exit. Paths containing whitespace use Linux
`/proc/$$/cwd` because Git v2.43.0 expands the wrapper path unquoted.
Only [skips.txt](skips.txt) supplies `GIT_SKIP_TESTS`. A test failure, a
harness error, an unused ID or an unlisted skip makes the run fail.

## Results

Final output of `zig build upstream`

```text
t1006-cat-file: 54 passed, 0 failed, 199 skipped
t1007-hash-object: 23 passed, 0 failed, 17 skipped
```

| Script | Passed | Skipped as unsupported | Remaining divergences |
| --- | ---: | ---: | ---: |
| t1006-cat-file | 54 | 199 | 0 |
| t1007-hash-object | 23 | 17 | 0 |

The same runner using built Git for every command and an empty manifest
passed all 253 and 40 tests respectively. The differential suite against
system Git reported `pass=127 fail=0 known=4`. The four previously known
differences are outside the enabled upstream assertions.

## Skips by reason

Each ID has one primary reason. This includes negative tests where rejecting
an unrecognized option could otherwise count as a pass. The `--stdin-paths`
group includes t1007.26–27 and t1007.29–30, which need blobs written by the
preceding skipped tests.

| Unsupported prerequisite | t1006 | t1007 |
| --- | ---: | ---: |
| `--batch` | 30 | 0 |
| `--batch-check` | 40 | 0 |
| `--batch-command` | 39 | 0 |
| `--batch-all-objects` | 10 | 0 |
| `--buffer` | 5 | 0 |
| `-z` or `-Z` in batch mode | 2 | 0 |
| `--follow-symlinks` | 33 | 0 |
| `--allow-unknown-type` | 24 | 0 |
| `--textconv` | 6 | 0 |
| `--filters` | 4 | 0 |
| `--path` | 6 | 3 |
| `--stdin-paths` | 0 | 11 |
| CRLF conversion via `.gitattributes` | 0 | 2 |
| `--no-filters` | 0 | 1 |

## Divergences

All the differences below were fixed and left enabled. With the same skip
list, before the fixes the runner reported

```text
t1006-cat-file: 35 passed, 19 failed, 199 skipped
t1007-hash-object: 16 passed, 7 failed, 17 skipped
```

For each example use a fresh `git init -q` repository, with `G=git` or
`G=/absolute/path/to/zigit`. The ZiGit column describes the original
behavior at `4c32335`. [Differential cases](../cases.sh) cover the fixes.

| Test | Minimal reproduction | Git | Original ZiGit |
| --- | --- | --- | --- |
| t1006.1–3 | `"$G" cat-file -e -p` (also `-p -t`, `-t -s`) | Exit 129, incompatible modes | Treated the second mode as an object name, exit 128 |
| t1006.31, 34, 37, 40 | `"$G" cat-file -e one two three` (also `-p`, `-t`, `-s`) | Exit 129 with `fatal: too many arguments` | Exit 129 with usage only |
| t1006.181 and t1007.39–40 | `"$G" hash-object -t bogus --literally -w --stdin </dev/null` | Hashes arbitrary type names, including long ones, and writes with `-w` | Rejected the type before processing `--literally`, exit 128 |
| t1006.182, 186, 190 | `"$G" cat-file -s "$short"` (also `-t`, `-p`) | `fatal: invalid object type` | Generic `BadHeader` and object info error |
| t1006.183, 187, 191 | `"$G" cat-file -s "$long"` (also `-t`, `-p`) | Reports the 32-byte header limit, then a mode-specific fatal error | Same generic `BadHeader` error |
| t1006.202 | `"$G" cat-file -e "$short"` | Exit 0 for an existing object of unknown type | Tried to parse its header, exit 128 |
| t1006.215 | `git init -q --bare b.git && cd b.git && o=$("$G" hash-object -w --stdin </dev/null) && git cat-file -s "$o"` | Writes in the bare repository and prints 0 | Wrote to the enclosing work tree, so the bare repository lacked the blob |
| t1007.2 | `"$G" hash-object --stdin --stdin </dev/null` | Rejects duplicate input, exit 129 | Hashed stdin once, exit 0 |
| t1007.31–34 | Tree inputs below, in order | Identifies a short tree, malformed mode, empty name or `duplicateEntries`, exit 128 | Same status with only a generic malformed-tree diagnosis |

For t1006.182–202 create the unusual objects with Git to isolate the reader.
In the original run t1006.181 also left t1006.205 without its type and OID
pair and t1006.211 and 214 without objects to remove. Git supplied those
fixtures and passed the type-error check and both cleanups. The writer fix
resolved all three dependent failures.

```sh
short=$(printf bogus | git hash-object -t bogus --literally -w --stdin)
long=$(printf bogus | git hash-object -t abcdefghijklmnopqrstuvwxyz1234679 --literally -w --stdin)
```

Reproduce t1007.31–34 with a 20-byte stand-in for the binary object ID.

```sh
echo abc | "$G" hash-object -t tree --stdin
printf '9100644 \0abcdefghijklmnopqrst' | "$G" hash-object -t tree --stdin
printf '100644 \0abcdefghijklmnopqrst' | "$G" hash-object -t tree --stdin
printf '100644 file\0abcdefghijklmnopqrst%.0s' a b | "$G" hash-object -t tree --stdin
```
