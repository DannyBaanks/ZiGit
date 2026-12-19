# Real TLS (verified against a local HTTPS server)

Until now the HTTPS client had only been exercised against GitHub. A local
server with a private CA showed that ZiGit could not trust any certificate
outside the system store: every `https://` clone failed with
`TlsInitializationFailed`, whatever the CA.

## Added

* `GIT_SSL_CAINFO` / `http.sslCAInfo` (a PEM file) and `GIT_SSL_CAPATH` /
  `http.sslCAPath` (a directory of hashed certificates). As in git they replace
  the system roots, and the environment wins over the configuration.
  See `HttpClient.configureTls` in `src/http_client.zig`.
* Verification is on by default. Git 2.43 checks whether
  `GIT_SSL_NO_VERIFY` exists. Even an empty string, `0` or `false` disables
  certificate and hostname verification, overriding `http.sslVerify=true`.
  Unset it to restore the configured policy. SNI remains enabled for DNS names.
* HTTPS uses `src/http_tls_client.zig` for both DNS names and IP literals.
  A response delimited by EOF needs TLS `close_notify`. A complete
  Content-Length or chunked body can finish without waiting for TLS shutdown.

## HTTP regression checks

The new loopback cases in `tests/cases.d/http.sh` and `tests/tls.sh` are
NOT_DEMONSTRATED in the sandbox, which blocks TCP sockets. An offline
comparison with Git 2.43 over local pipes exercised EOF, framed responses,
verification settings, cross-port redirects and alternates, cookie records,
invalid proxy exclusions and WebDAV 423. This used a test build with a pipe
transport. The regular binary also runs `http.ssl-config-local` without TCP.

Git follows discovery redirects with `initial` or `true`. Object alternates
require `true`. ZiGit warns and isolates the destination on a change of
scheme, host or effective port. Git can forward custom headers to alternates
and reuse sensitive headers on subsequent requests. ZiGit suppresses them.
Git with the tested libcurl also sends CRLF embedded in `http.userAgent` or
`http.extraHeader`. ZiGit rejects both. The differential suite marks these
intentional differences as `known`.

## Verified (`zig build tls`, `tests/tls.sh`)

Throwaway CA and certificates, `git-http-backend` behind Python `ssl`, git as
the oracle. Each case clones a two-commit repository:

| case | git | zigit |
|---|---|---|
| CA via `http.sslCAInfo`, `GIT_SSL_CAINFO`, `http.sslCAPath` | ok | ok |
| server limited to TLS 1.2 / to TLS 1.3 | ok | ok |
| no CA given (untrusted) / wrong CA | refuses | refuses |
| hostname mismatch / expired certificate | refuses | refuses |
| connect by IP, certificate with `IP:` SAN | ok | ok |

Also checked by hand: a clone from github.com still works with the system CA.

## Known differences

* Connecting by IP address now works: the TLS client in `src/http_tls_client.zig`
  checks `iPAddress` SAN entries and omits SNI for IP literals (this table was
  a documented divergence until the dumb-HTTP/TLS work).
* Client certificates, per-URL settings, `http.sslVersion` and HTTP proxies
  have differential cases in `tests/cases.d/http.sh`; the TLS ones compare the
  exit code only. `https://` proxies are refused, and there is no pinning.
* Only RSA-2048 server certificates were tested against the local server;
  GitHub covers ECDSA with the system roots.
* Windows and macOS only compile; their system certificate stores were not
  exercised.
