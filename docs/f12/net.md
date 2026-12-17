# F12 network transport

Work started at `4769e8e` on `swarm/f12-net`. The checkout's Git metadata
is read-only in this sandbox. The commits use a private copy in
`.zig-cache/git` and a local worker identity. Import the branch from
`.zig-cache/net.bundle`. No remote was contacted and no packages were installed.

## Scope

`src/net.zig` connects the existing clone, fetch, push and ls-remote code
to SSH, git protocol streams and HTTP RPCs. The two shared Zig changes
are dispatch in `src/main.zig` and the carrier interface, option handling,
negotiation and clone integration in `src/cmd_transport.zig`. The latter
also exposes the F7 service loop with a supplied repo and reader. The
pkt-line codec, pack codecs, graph validation, ref transaction and checkout
logic are shared with local transfer. ZiGit does not invoke Git as a backend.
Tests use Git 2.43.0 as the peer and oracle.

* SSH supports scp syntax, ssh://, git+ssh:// and ssh+git://. It selects
  GIT_SSH_COMMAND, core.sshCommand, GIT_SSH or ssh in priority order.
  Configured shell commands receive the generated arguments through "$@".
  GIT_SSH is a single executable name. GIT_SSH_VARIANT and ssh.variant
  select ssh, plink, putty, tortoiseplink, simple or auto with a -G probe.
  Ports, -4/-6, -batch, SendEnv, home-relative names and remote shell
  quoting are covered. Tests use scripts, without an SSH server or keys.
* The clients read combined config and check GIT_ALLOW_PROTOCOL,
  protocol.<name>.allow, protocol.allow and GIT_PROTOCOL_FROM_USER.
  Network fetch normally requests v2, falling back to the advertisement
  actually received. Protocol 1 is explicit. Push uses 0 or explicit 1.
  v2 uses ls-refs, peel, symrefs, unborn when offered and a single fetch
  round with done. Clones send ref-prefix filters. Local peers retain
  the original default and accept explicit protocol.version. Handshake
  tracing is a subset of GIT_TRACE_PACKET.
* git:// sends the initial service, path, virtual host and extra version
  parameter. GIT_PROXY_COMMAND can supply the stream. `daemon` accepts
  --inetd or a serial TCP listener restricted to 127.0.0.1, --listen,
  --port, --reuseaddr, --verbose, --pid-file, --base-path, directory
  restrictions, --export-all, --informative-errors and the specific
  --interpolated-path=<base>/%H%D template. Service switches include
  --enable, --disable, --allow-override and --forbid-override for
  upload-pack and receive-pack. Per-repo daemon.uploadpack and
  daemon.receivepack can override defaults unless forbidden.
* The daemon and CGI check git-daemon-export-ok unless export is
  explicitly enabled. The resolver rejects traversal and checks the
  canonical repository directory against configured roots. Gitfiles
  and linked worktrees are excluded. Use trusted repositories on a
  trusted host. There is no isolation from concurrent local filesystem
  changes, no connection timeout, no access hook and no daemon authentication.
* `http-backend` serves smart info/refs and stateless upload-pack and
  receive-pack POSTs. It reads GIT_PROJECT_ROOT and PATH_INFO or
  PATH_TRANSLATED, GIT_HTTP_EXPORT_ALL, GIT_PROTOCOL or HTTP_GIT_PROTOCOL,
  REMOTE_USER, http.uploadpack and http.receivepack. A receive requires
  explicit enablement or an authenticated CGI user by default. Body
  handling supports CONTENT_LENGTH, EOF, raw chunk framing indicated by
  HTTP_TRANSFER_ENCODING and gzip with CRC and size checks. Compressed
  and decoded inputs are capped at 64 MiB each.
* The HTTP client uses Zig's std.http.Client including its TLS support.
  It checks content types, sends Git-Protocol, supports repeated
  http.extraHeader and empty resets, follows same-origin discovery
  redirects and retries a Basic challenge through the credential chain.
  GIT_SMART_HTTP=0 reports unsupported dumb HTTP. A POST is buffered in
  memory and a response is limited to 128 MiB. There is no dumb HTTP,
  cross-origin or POST redirect, proxy configuration, cookie jar, custom
  TLS configuration or large-request streaming. Avoid putting secrets
  in URLs, which can be persisted in origin config and diagnostics.
* `credential fill|approve|reject` parses fields and URL input, handles
  helper chains, resets, partial credentials, quit, expiration, OAuth
  refresh tokens, wwwauth[], URL-scoped username and useHttpPath and
  askpass. Named external helpers use the git-credential-NAME convention.
  Trusted configuration can also specify an absolute helper or a shell
  snippet. The built-in store handles --file, HOME and XDG paths, URL
  escaping and selective erase. It creates an exclusive mode 0600 lock,
  reads the prior contents under lock, writes the replacement and renames.
  The file is plaintext. There is no TTY prompt, full URL normalization,
  credential-cache daemon or general shell expansion of store filenames.
* send-pack, fetch-pack plumbing and archive RPCs were deferred. They
  would need their own option handling, output and tests. F7 limits on
  negotiation, shallow history, partial clone and refspecs still apply.
  See the skip manifest for specific server option and trace differences.

## Differential evidence

`tests/cases.d/net.sh` compares fake SSH argv and environment, v0/v1/v2
clone, fetch and push, transport denial, daemon permission checks and
ref negotiation, CGI headers and pack requests, helper resolution and
on-disk credentials. Pack layout can differ. The transfer tests check
Git-readable refs and fsck before removing disposable receivers.
`tests/net_wire.py` produces pkt-lines and a two-ref push using a Git
fixture pack. The raw chunk test supplies the dechunked equivalent to
Git, as a CGI server normally does. The advertisement test compares the
common header and service preamble because advertised feature sets differ.

`tests/net_loopback.py` is a Python 3 standard-library CGI runner and
daemon test driver. On a host with loopback available the differential
suite also exercises both client/server directions and ZiGit against itself
at random 127.0.0.1 ports for git://, HTTP, redirects and Basic challenges.
This sandbox denies socket creation (EPERM). The escalation requests failed.
The git:// proxy tests instead connect unmodified client and daemon binaries
through stdin and stdout and cover all three peer combinations at each
protocol version. No Internet smoke check was made.

| Reproduction | Difference and fix |
| --- | --- |
| `GIT_SSH_VARIANT=ssh git clone -4 '[host:42]:src'` with fake SSH | Bracketed numeric ports went into the hostname. Separate a single colon from IPv6 and pass -p or -P. |
| `git ls-remote ssh://u@::1/source` with fake SSH | The last IPv6 group became port 1. Keep a multi-colon host intact. |
| `git clone foo:bar` with an existing repo of that name | Prefer that directory over scp syntax. |
| `git -c protocol.version=2 clone file://$PWD/empty dst` after init -b custom | Remember the unborn HEAD target and initialize that branch. |
| `git clone --no-local source copy` with empty SHA-256 source | Accept the option since F7 already transfers via a pack peer. |
| POST a chunked v2 ls-refs body to CGI | The exclusive delimiter reader left LF in the request. Consume the full size and trailer lines. |
| Store pass1, erase the same user with pass2, then get | Compare the supplied password before erasing. |
| Run t0302 after chmod -r and truncation of the HOME file | Allow a zero-length file to be replaced. Preserve unreadable nonempty files. |
| Send a long wwwauth[] field to fill | Return the header intact and keep it separate from the host field. |

## Fault checks

The new probes in `tests/net_faults.sh` run through `tests/faults.sh`.
They count syscalls per PID and name, inject ENOSPC and EIO into pack
and ref writes and EIO at publication, reject leftover locks, objects,
logs or partial refs and retry the identical request. The receiver can
return protocol ng with process status zero, so the checks use the
destination state and trace. Store probes require the original credential
and no lock on failure, then the complete replacement on retry. The
isolated run reported `faults: pass=37 fail=0`. ptrace was unavailable.
The full run uses `ZIGIT_FAULT_INJECTOR="$PWD/tests/refsfaults_inject.py"`.

## Upstream Git 2.43.0

The wrapper routes credential and http-backend commands in the corresponding
scripts, and daemon, clone, fetch, push and ls-remote in the new protocol
scripts, including leading -C and -c. Git still handles fixture setup,
pull and other commands. Counts cover scripts including these operations.
The existing t5601 routing is unchanged. Its old SSH skips were removed.
The runner selects a free loopback port and sets GIT_TEST_GIT_DAEMON=true
when possible. A script without TAP counts contributes nothing to the sums.

```text
t0300-credentials: 46 passed, 0 failed, 0 skipped
t0301-credential-cache: skipped (credential-cache daemon not implemented)
t0302-credential-store: 65 passed, 0 failed, 0 skipped
t5560-http-backend-noserver: 10 passed, 0 failed, 4 skipped
t5562-http-backend-content-length: 16 passed, 0 failed, 0 skipped
t5570-git-daemon: skipped (loopback sockets forbidden)
t5700-protocol-v1: skipped (loopback sockets forbidden)
t5702-protocol-v2: skipped (loopback sockets forbidden)
t5810-proto-disable-local: 54 passed, 0 failed, 0 skipped
t5811-proto-disable-git: skipped (loopback sockets forbidden)
t5812-proto-disable-http: skipped (Apache unavailable)
t5813-proto-disable-ssh: 81 passed, 0 failed, 0 skipped
new TAP scripts: 6, 272 passed, 0 failed, 4 skipped
```

The t5560 skips cover dumb HTTP. The Apache-dependent t5812, t5551,
t5541 and HTTP portions of the protocol scripts require lib-httpd.
Apache is absent. The runner lists t0301 as a whole-script skip because
the Unix credential cache was deferred.

As a separate diagnostic, temporary copies of t5700, t5702 and t5811
used a proxy script executing ZiGit daemon --inetd with the same service
settings instead of the TCP startup fixture. The original Git sources
were read-only. Those runs yielded the following results, excluded from
the official totals.

```text
t5700-protocol-v1: 18 passed, 0 failed, 0 skipped
t5702-protocol-v2: 21 passed, 0 failed, 28 skipped
t5811-proto-disable-git: 26 passed, 0 failed, 0 skipped
```

The analogous proxy experiment for t5570 produced
`t5570-git-daemon: 18 passed, 3 failed, 1 skipped`. The proxy bypasses
the verbose TCP connect messages checked by cases 3–5. Case 20 passed
after quoting the interpolation argument in the diagnostic wrapper.
The Perl socket probe could not run. The native listener, pid file,
restart and TCP error behavior remain unverified.

## Offline HTTP diagnostic

A scratch build replaced only the network stream callbacks of std.Io
with a test adapter using anonymous pipes. The Python CGI handler in
`tests/net_loopback.py` received real HTTP request bytes from std.http.Client
and sent the CGI response back as HTTP. This exercised the ZiGit client
against git http-backend and ZiGit http-backend. All 12 runs passed
(two backends, protocols 0 and 2, plain discovery, same-origin redirect
or a Basic challenge). Each checked ls-remote --symref against Git,
clone, incremental fetch, atomic two-branch push, refs and strict fsck.
The adapter was confined to the scratch build. The committed TCP driver
also covers Git's HTTP client. That direction, live TCP and HTTPS/TLS
were not exercised in this sandbox.

## Final verification

The negative control used `git archive 4769e8e` in `.zig-cache/before`.
The following lines are from `bash tests/diff.sh <binary> '^net\.'` for
BASE and the installed build respectively. No socket-dependent cases
are included in either total.

```text
pass=0 fail=42 known=0
pass=42 fail=0 known=0
```

The four project gates ran serially with `nice zig build <step> -j2 --summary all`.
The four known differences concern corrupt loose objects and predate F12.

```text
zig build test
Build Summary: 3/3 steps succeeded; 23/23 tests passed
test success
zig build diff
pass=1398 fail=0 known=4
Build Summary: 3/3 steps succeeded
diff success
zig build faults
refs: 88 ZiGit injections, 79 Git injections
faults: pass=393 fail=0
Build Summary: 3/3 steps succeeded
faults success
zig build upstream
t5601-clone: 79 passed, 0 failed, 26 skipped
t3403-rebase-skip: 8 passed, 0 failed, 12 skipped
Build Summary: 3/3 steps succeeded
upstream success
208 TAP scripts: 10236 passed, 0 failed, 2356 skipped
7 whole-script skips
```
