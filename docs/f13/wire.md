# F13 wire plumbing

Based on `85d05931`, branch `swarm/f13-wire`. This checkout uses
`GIT_DIR=.zig-cache/git GIT_WORK_TREE=.` for commits and the full branch bundle
`.zig-cache/wire.bundle`. The checkout's original Git metadata stays untouched.

## What changed and how to reproduce it

The examples assume a repository called `source` with main, topic, a tag
and two commits, plus an empty bare repository called `sink`. Run
`nice zig build` first. The executable below is `zig-out/bin/zigit`.

* **Redirected HTTP v2**. An idle accepted connection in the serial Python
  CGI server can prevent it from processing the next request. Keep a stream
  open without sending bytes, then issue a GET for
  `/redirect/source/info/refs?service=git-upload-pack` on a second stream.
  With the serial dispatcher the second client times out. With
  `ThreadingHTTPServer`, redirect, authentication challenge, v2 discovery,
  wrong content type and an ls-refs POST all complete while the first stream
  remains idle. The POST also checks transfer.hideRefs. The differential
  case uses connected Unix streams and runs both CGI implementations.
  This reproduces a server stall. The original intermittent TCP timeout
  remains unconfirmed because this sandbox denies IPv4 sockets.
* **Credential cache**. `zigit credential-cache--daemon relative` now rejects
  a relative socket path like Git. Use `credential-cache [--timeout=N]
  [--socket=/absolute/path] store|get|erase|exit` or configure
  `credential.helper=cache`. Store starts the in-memory daemon, which
  acknowledges readiness and expires entries using a monotonic clock.
  Default lifetime is 900 seconds. An existing private
  `~/.git-credential-cache` takes precedence over
  `$XDG_CACHE_HOME/git/credential` (default `~/.cache/git/credential`).
  The daemon accepts `--debug`. Linux only, using statx and /proc/self/fd
  to check and pin the socket directory. The cache unit test uses a
  socketpair to check a failed reply, subsequent lookup, erase and expiry.
  Live daemon startup, interoperation and client write faults need bind
  permission. Stale sockets after abnormal daemon termination may require
  manual removal.
* **Pack plumbing**. Try `zigit -C sink fetch-pack --all --no-progress ../source`
  or `echo topic | zigit -C source send-pack --atomic --stdin ../sink main`.
  The baseline lacked both commands. They reuse F7 negotiation, object
  transfer and ref transactions and F12 carriers. Fetch prints selected
  IDs and names without updating tracking refs or FETCH_HEAD. Tests cover
  duplicate stdin refs, missing refs, advertised IDs, --diag-url, -k/--keep,
  --upload-pack, --receive-pack, --exec, --force, --dry-run, deletes and
  rejection. --thin is accepted, packs remain self-contained. No progress
  meter. --filter warns and fetches without filtering. Upload uses v0 or
  v2, receive uses the existing receive-pack protocol even with version=2.
  Local paths, file URLs and fake SSH were exercised. Real git:// and
  smart HTTP(S) client connections remain unverified here.
* **Depth**. `zigit -C sink fetch-pack --depth=1 ../source refs/heads/main`
  writes the boundary to sink/shallow. Verify by setting main to the
  returned tip and running `git -C sink rev-list --count main`. The server
  walks parents breadth first and the client stages shallow changes with
  pack publication. Tests use v0 and v2 locally and via fake SSH.
  Relative deepening, complete unshallow negotiation, hidden unadvertised
  wants and porcelain shallow workflows remain outside this implementation.
* **Archive**. `printf '0012argument HEAD\n0000' | zigit upload-archive--writer source`
  produces tar bytes. `HEAD^` is denied by default. The old local shortcut
  could already create a ZIP from a file URL. Now
  `zigit archive --remote=source --exec=./serve HEAD` actually contacts the
  selected service using argument packets, ACK and sidebands. The writer
  runs in a child ZiGit process. Client output files use a lock and rename.
  Remote writer options cannot read arbitrary --add-file paths or select
  an output file on the server. Tests include Git as client, ZIP output,
  SSH and a git:// proxy driving daemon --inetd --enable=upload-archive.
  HTTP archive and general shell fragments in service overrides are unsupported.
* **Restricted shell**. `zigit shell -c "git-upload-pack 'source'"` dispatches
  a quoted path to a built-in service. receive-pack and upload-archive also
  work. Appending `; echo unexpected` is rejected. Administrator commands
  run directly under ~/git-shell-commands. Interactive mode supports help,
  no-interactive-login and exit/quit/bye. No CVS server or login-shell
  installation is provided.
* **Helper URLs**. `zigit ls-remote ext::false` is denied by default.
  With explicit protocol permission, ext:: expands %s, %S, %%, escaped
  spaces, %G and %V and sets both service environment variables.
  `ext::fake-daemon %G/one.git` exposed a daemon that rejected a missing
  virtual host when --interpolated-path was configured. The base path is
  now used for that request. fd:: accepts an inherited bidirectional
  descriptor or a pair such as `fd::7,8/info`. Unknown schemes such as
  `example::source` and `example://source` start git-remote-example,
  request capabilities and switch to smart transport after connect.
  The test helper answers connect with a blank line and serves upload-pack.
  These are integrated URL handlers. Standalone remote-ext/remote-fd
  commands, named-remote argument fidelity, list/fetch/push helper batches,
  stateless-connect, import/export and marks remain open. The latter need
  different framing or ref and object exchange beyond a connected stream.
  t5801 uses import/export. It and t5815 (submodule routing) were not added.

## Verification

The cases live in `tests/cases.d/wire.sh`. Run
`bash tests/diff.sh zig-out/bin/zigit '^wire\.'`. With the same current
harness, the binary built from a Git archive of 85d05931 reported
`pass=2 fail=38 known=0`. The current binary reported
`pass=40 fail=0 known=0`. The two baseline passes were archive-file and
cgi-redirect. The latter tests a Python change, so its separate control
restored the serial dispatcher and reported `pass=0 fail=1 known=0`.
The three live cache pairings require Unix socket binding.

The send-pack injection loop counts calls per traced process and checks
rollback of objects, refs, logs and locks, then retries and runs strict
fsck. The cache probe targets the client's first socket write and checks
the old password survives. ptrace was denied, so the local fault suite
used `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"`.

Shared changes include dispatch in main, credential parsing and helper
routing in net_credential, endpoint and stream handling in net, daemon
routing in cmd_net, pack negotiation and publication in cmd_transport
and transport, Transaction.stageShallow in refs, and splitting archive
generation from the remote client in export_archive. No Git backend is
used. User-selected helpers and test peers are external processes.

### Git 2.43.0 upstream

The runner dispatches shell services for t9850, clone/pull/daemon for
t5802, send-pack/push/receive-pack for t5400 and direct fetch-pack in
the transport group for t5500. Setup and other commands can still run
in Git. The archive scripts already routed archive. t5400 skips shell
fragments, auto-gc and alternate .have tracing. t5500.63 now runs and
t5500.65 skips the hidden tip request. The other existing upstream
exclusions remain listed in tests/upstream/skips.txt.

```
t0301-credential-cache: skipped (Unix socket bind/connect forbidden)
t5000-tar-tree: 69 passed, 0 failed, 18 skipped
t5003-archive-zip: 77 passed, 0 failed, 0 skipped
t5802-connect-helper: 8 passed, 0 failed, 0 skipped
t9850-shell: 5 passed, 0 failed, 0 skipped
t5400-send-pack: 13 passed, 0 failed, 3 skipped
t5500-fetch-pack: 317 passed, 0 failed, 57 skipped
```

The full run counted 10,859 passed, 0 failed and 2,422 skipped across
234 scripts with TAP counts. Seven more scripts were skipped entirely.
t0301 requires Unix socket binding. t5570, t5700, t5702 and t5811 require
loopback. t5812 requires Apache and t0034 requires sudo opt-in.

The coordinator still needs to run the five repetitions of every TCP
mode, version and peer pair, including redirect v2 with Git as client
and ZiGit as backend. Also rerun t0301, live cache peer tests and faults
with strace where Unix sockets and ptrace are available.

### Build summaries

All steps ran serially under nice with TMPDIR and the Zig global cache
under .zig-cache. Cache cleanup interrupted the first differential run
by removing its executable. The results below use the full successful
rerun after rebuilding. The four known cases are the existing corrupt
object differences.

```
zig build test --summary all
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
zig build diff --summary all
pass=1573 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
zig build faults --summary all
faults: pass=450 fail=0
Build Summary: 3/3 steps succeeded
faults success
zig build upstream --summary all
Build Summary: 3/3 steps succeeded
upstream success
```
