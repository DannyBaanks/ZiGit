# Real TLS (verified against a local HTTPS server)

Until now the HTTPS client had only been exercised against GitHub. A local
server with a private CA showed that ZiGit could not trust any certificate
outside the system store: every `https://` clone failed with
`TlsInitializationFailed`, whatever the CA.

## Added

* `GIT_SSL_CAINFO` / `http.sslCAInfo` (a PEM file) and `GIT_SSL_CAPATH` /
  `http.sslCAPath` (a directory of hashed certificates). As in git they replace
  the system roots, and the environment wins over the configuration.
  Implemented in `src/net_http.zig` (`Session.trustFromConfig`).
* `http.sslVerify=false` and `GIT_SSL_NO_VERIFY` are **refused** with
  `SslVerifyDisabledUnsupported` instead of being ignored: std.http.Client has
  no way to skip verification, and silently verifying would hide the setting.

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
* `sslVerify=false` and `GIT_SSL_NO_VERIFY` are rejected with an error.
  Client certificates, per-URL settings, `http.sslVersion` and HTTP proxies
  have differential cases in `tests/cases.d/http.sh`; the TLS ones compare the
  exit code only. `https://` proxies are refused, and there is no pinning.
* Only RSA-2048 server certificates were tested against the local server;
  GitHub covers ECDSA with the system roots.
* Windows and macOS only compile; their system certificate stores were not
  exercised.
