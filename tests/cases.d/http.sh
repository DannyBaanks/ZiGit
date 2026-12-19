# Differential cases for dumb HTTP, http-fetch, http-push, proxy, cookies,
# http.<url>.*, http.sslVersion, http.sslCert/sslKey, and HTTPS IP-in-SAN.
# shellcheck shell=bash disable=SC2016

# A local object exercises HTTP configuration without opening a socket.
# The separate tls-no-verify case checks the handshake against an untrusted CA.
t http.ssl-config-local exact '
git init -qb main work &&
git -C work commit -qm local --allow-empty &&
oid=$(git -C work rev-parse HEAD) || exit 1
unset GIT_SSL_NO_VERIFY
for value in 0 false "" 1; do
    GIT_SSL_NO_VERIFY="$value" timeout 15 $G -C work -c http.sslVerify=true http-fetch -a "$oid" https://example.invalid/r || exit $?
done
timeout 15 $G -C work -c http.sslVerify=false http-fetch -a "$oid" https://example.invalid/r'

if python3 "$HERE/net_loopback.py" port >/dev/null; then

http_setup='
git init -qb main work &&
printf "hello\n" >work/a.txt &&
mkdir -p work/sub &&
printf "world\n" >work/sub/b.txt &&
git -C work add a.txt sub/b.txt &&
git -C work commit -qm initial &&
git -C work tag -am release v1 &&
git -C work branch topic &&
git init -qb main --bare bare.git &&
git -C work push -q ../bare.git main topic v1 &&
git -C bare.git update-server-info'

# Helper snippet: starts a static dumb HTTP server serving $1, writes port to $2.
http_static_srv='
cat >static_srv.py <<\PY
import functools, http.server, sys
root, portfile = sys.argv[1], sys.argv[2]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
'

# 1. Dumb HTTP clone, ls-remote, and incremental fetch (loose objects)
t http.dumb-loose exact "$http_setup && $http_static_srv"'
python3 static_srv.py bare.git port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
timeout 15 $G ls-remote --symref "http://127.0.0.1:$P" &&
timeout 15 $G clone -q "http://127.0.0.1:$P" copy &&
printf "second\n" >work/c.txt &&
git -C work add c.txt &&
git -C work commit -qm second &&
git -C work push -q ../bare.git main &&
git -C bare.git update-server-info &&
timeout 15 $G -C copy fetch -q origin &&
git -C copy show-ref &&
git -C copy log --format="%H %s" origin/main &&
cat copy/a.txt copy/sub/b.txt &&
git -C copy fsck --strict
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git copy
exit $rc'

# 2. Dumb HTTP clone and fetch (packed objects only via objects/info/packs)
t http.dumb-packed exact "$http_setup && $http_static_srv"'
git -C bare.git repack -adq &&
git -C bare.git update-server-info || exit 1
python3 static_srv.py bare.git port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
timeout 15 $G clone -q "http://127.0.0.1:$P" copy &&
printf "packed2\n" >work/p2.txt &&
git -C work add p2.txt &&
git -C work commit -qm packed2 &&
git -C work push -q ../bare.git main &&
git -C bare.git repack -adq &&
git -C bare.git update-server-info &&
timeout 15 $G -C copy fetch -q origin &&
git -C copy show-ref &&
git -C copy log --format="%H %s" origin/main &&
git -C copy fsck --strict
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git copy
exit $rc'

# 3. Dumb HTTP alternates (objects/info/http-alternates)
t http.dumb-alternates exact "$http_setup && $http_static_srv"'
mkdir srvroot &&
mv bare.git srvroot/base.git &&
git init -qb main --bare srvroot/child.git &&
printf "%s/srvroot/base.git/objects\n" "$PWD" >srvroot/child.git/objects/info/alternates &&
printf "../../base.git/objects\n" >srvroot/child.git/objects/info/http-alternates &&
printf "child\n" >work/child.txt &&
git -C work add child.txt &&
git -C work commit -qm child &&
git -C work push -q ../srvroot/child.git main &&
git -C srvroot/child.git update-server-info || exit 1
python3 static_srv.py srvroot port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
if timeout 15 $G clone -q "http://127.0.0.1:$P/child.git" copy_def 2>/dev/null; then echo UNEXPECTED_DEF_OK; else echo default-follow-blocks-alt; fi &&
timeout 15 $G -c http.followRedirects=true clone -q "http://127.0.0.1:$P/child.git" copy 2>clone.err &&
sed "s/:$P\//:<PORT>\//g" clone.err &&
git -C copy log --format="%H %s" &&
cat copy/a.txt copy/child.txt &&
git -C copy fsck --strict
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work srvroot copy copy_def
exit $rc'

# Two origins on the same host, with a record of headers received by the second.
http_origins="$http_setup"'
mkdir -p child/objects/info &&
cp -r bare.git/info bare.git/HEAD child/ &&
cat >origins.py <<\PY
import http.server, threading
class Target(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if "info/refs" in self.path:
            open("discovery", "a").write(str("Authorization" in self.headers or "Cookie" in self.headers) + "\n")
        elif "objects/" in self.path and ("Authorization" in self.headers or "X-Private" in self.headers):
            open("forwarded", "w").write("received\n")
        super().do_GET()
class Source(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if "X-Injected" in self.headers:
            open("injected", "w").write("received\n")
        if self.path.startswith("/start/"):
            self.send_response(302)
            self.send_header("Location", base + self.path[len("/start"):])
            self.end_headers()
        else:
            super().do_GET()
target = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Target)
base = f"http://127.0.0.1:{target.server_port}/bare.git"
open("child/objects/info/http-alternates", "w").write(base + "/objects\n")
threading.Thread(target=target.serve_forever, daemon=True).start()
source = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Source)
open("ports", "w").write(f"{source.server_port} {target.server_port}\n")
source.serve_forever()
PY
python3 origins.py >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s ports ] && break; sleep .05; done
read -r P Q <ports || exit 1
url="http://127.0.0.1:$P"
oid=$(git -C work rev-parse HEAD)'

t http.redirect-origin exit "$http_origins"'
for follow in false initial true; do
    timeout 15 $G -c http.followRedirects=$follow -c "http.extraHeader=Authorization: Basic YTpi" \
        -c "http.extraHeader=Cookie: tok=private" ls-remote "$url/start" 2>err
    echo "$follow $?"
    if [ "$follow" != false ]; then sed "s/:$Q\//:<PORT>\//g" err; fi
done
cat discovery'

t http.alternate-origin exit "$http_origins"'
for follow in false initial true; do
    git init -q "$follow" || exit 1
    timeout 15 $G -c http.followRedirects=$follow -C "$follow" http-fetch -a "$oid" "$url/child" 2>err
    echo "$follow $?"
    sed -n "s/:$Q\//:<PORT>\//gp" err
done
git -C true cat-file -p "$oid:a.txt"'

t http.alternate-private known "$http_origins"'
git init -q dst &&
timeout 15 $G -C dst -c http.followRedirects=true -c "http.extraHeader=X-Private: sentinel" http-fetch -a "$oid" "$url/child" &&
git -C dst cat-file -p "$oid:a.txt" &&
if test -f forwarded; then cat forwarded; else echo isolated; fi' \
    "git 2.43 forwards extra headers to alternate stores. ZiGit isolates the other origin"

for key in userAgent extraHeader; do
    t "http.crlf-$key" known "$http_origins"'
    value=$(printf "test\r\nX-Injected: yes")
    if [ "$key" = extraHeader ]; then value="X-Test: $value"; fi
    timeout 15 $G -c "http.$key=$value" ls-remote "$url/child"
    rc=$?
    if test -f injected; then cat injected; fi
    exit $rc' \
        "git 2.43/libcurl sends embedded CRLF in $key. ZiGit refuses it before connecting"
done

# 4. GIT_SMART_HTTP=0 forces dumb HTTP (no ?service= query parameter)
t http.dumb-force-env exact "$http_setup"' &&
cat >force_srv.py <<\PY
import functools, http.server, sys
root, portfile, qlog = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        if "info/refs" in self.path:
            open(qlog, "a").write(self.path + "\n")
        super().do_GET()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 force_srv.py bare.git port qlog >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
GIT_SMART_HTTP=0 timeout 15 $G clone -q "http://127.0.0.1:$P" copy &&
cat qlog &&
git -C copy show-ref &&
git -C copy fsck --strict
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git copy
exit $rc'

# 5. Standalone http-fetch: loose, packed, -w, --stdin, -c
t http.fetch-loose-and-packed exact "$http_setup && $http_static_srv"'
oid=$(git -C bare.git rev-parse refs/heads/main) || exit 1
python3 static_srv.py bare.git port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
git init -qb main dst1 &&
timeout 15 $G -C dst1 http-fetch -a -w heads/fetched "$oid" "http://127.0.0.1:$P" &&
git -C dst1 show-ref &&
git -C dst1 cat-file -p refs/heads/fetched:sub/b.txt &&
git -C dst1 fsck --strict &&
git -C bare.git repack -adq &&
git -C bare.git update-server-info &&
git init -qb main dst2 &&
printf "%s\trefs/heads/main\n" "$oid" | timeout 15 $G -C dst2 http-fetch -a --stdin "http://127.0.0.1:$P" &&
git -C dst2 cat-file -p "$oid:a.txt" &&
git -C dst2 fsck --strict &&
git init -qb main dst3 &&
timeout 15 $G -C dst3 http-fetch -c "$oid" "http://127.0.0.1:$P" &&
git -C dst3 cat-file -t "$oid"
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git dst1 dst2 dst3
exit $rc'

# 6. Standalone http-push over WebDAV (initial push, ff push, dry-run, non-ff reject, force, delete)
http_dav_setup='
git init -qb main work &&
printf "v1\n" >work/f.txt &&
git -C work add f.txt &&
git -C work commit -qm c1 &&
git -C work branch topic &&
git init -qb main --bare remote.git &&
git -C remote.git update-server-info &&
cat >dav_srv.py <<\PY
import http.server, os, sys
root, portfile = sys.argv[1], sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _fp(self):
        return os.path.join(root, self.path.split("?", 1)[0].lstrip("/"))
    def _body(self):
        if self.headers.get("Expect", "").lower() == "100-continue":
            self.send_response_only(100, "Continue")
            self.end_headers()
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            out = bytearray()
            while True:
                n = int(self.rfile.readline().split(b";")[0], 16)
                if n == 0:
                    self.rfile.readline()
                    break
                out += self.rfile.read(n)
                self.rfile.readline()
            return bytes(out)
        cl = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(cl) if cl else b""
    def _send(self, code, data=b"", ctype=None, extra=None, head_len=None):
        self.send_response(code)
        if ctype: self.send_header("Content-Type", ctype)
        if extra:
            for k, v in extra.items(): self.send_header(k, v)
        self.send_header("Content-Length", str(head_len if head_len is not None else len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        if data and self.command != "HEAD": self.wfile.write(data)
        self.close_connection = True
    def do_PROPFIND(self):
        _ = self._body()
        depth = self.headers.get("Depth", "0")
        fp = self._fp()
        if not os.path.exists(fp): return self._send(404)
        url_path = self.path.split("?", 1)[0]
        entries = [(url_path, os.path.isdir(fp))]
        if depth == "1" and os.path.isdir(fp):
            base = url_path.rstrip("/")
            for name in sorted(os.listdir(fp)):
                child = os.path.join(fp, name)
                isd = os.path.isdir(child)
                entries.append((f"{base}/{name}" + ("/" if isd else ""), isd))
        items = []
        for href, isd in entries:
            rt = "<D:collection/>" if isd else ""
            items.append(
                f"<D:response><D:href>{href}</D:href><D:propstat><D:prop>"
                f"<D:resourcetype>{rt}</D:resourcetype>"
                f"<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope>"
                f"<D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>"
                f"</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            )
        xml = ("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">" + "".join(items) + "</D:multistatus>").encode()
        self._send(207, xml, "text/xml; charset=utf-8")
    def do_GET(self):
        fp = self._fp()
        if os.path.isfile(fp): self._send(200, open(fp, "rb").read())
        else: self._send(404)
    def do_HEAD(self):
        fp = self._fp()
        if os.path.isfile(fp): self._send(200, b"", head_len=os.path.getsize(fp))
        else: self._send(404)
    def do_MKCOL(self):
        _ = self._body()
        os.makedirs(self._fp(), exist_ok=True)
        self._send(201)
    def do_PUT(self):
        data = self._body()
        fp = self._fp()
        os.makedirs(os.path.dirname(fp), exist_ok=True)
        open(fp, "wb").write(data)
        self._send(201)
    def do_MOVE(self):
        _ = self._body()
        dest = self.headers.get("Destination", "")
        rel = dest.split("://", 1)[-1].split("/", 1)[-1].lstrip("/")
        dst = os.path.join(root, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        os.replace(self._fp(), dst)
        self._send(201)
    def do_DELETE(self):
        _ = self._body()
        fp = self._fp()
        if os.path.isfile(fp): os.unlink(fp)
        self._send(204)
    def do_LOCK(self):
        _ = self._body()
        if os.path.exists("deny") and self.path == open("deny").read().strip():
            open("denied", "a").write(self.path + "\n")
            return self._send(423)
        tok = "opaquelocktoken:test-lock-1"
        xml = f"<?xml version=\"1.0\" encoding=\"utf-8\"?><D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock><D:locktoken><D:href>{tok}</D:href></D:locktoken><D:timeout>Second-600</D:timeout></D:activelock></D:lockdiscovery></D:prop>".encode()
        self._send(200, xml, "text/xml; charset=utf-8", {"Lock-Token": f"<{tok}>"})
    def do_UNLOCK(self):
        _ = self._body()
        self._send(204)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 dav_srv.py remote.git port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)'

t http.push-webdav exit "$http_dav_setup"'
timeout 15 $G -C work http-push "http://127.0.0.1:$P/" main topic &&
git -C remote.git show-ref &&
git -C remote.git fsck --strict &&
printf "v2\n" >work/f.txt &&
git -C work add f.txt &&
git -C work commit -qm c2 &&
timeout 15 $G -C work http-push --dry-run "http://127.0.0.1:$P/" main &&
echo "after-dry-run: $(git -C remote.git rev-parse refs/heads/main)" &&
timeout 15 $G -C work http-push "http://127.0.0.1:$P/" main &&
echo "after-ff: $(git -C remote.git rev-parse refs/heads/main)" &&
git -C work checkout -q --orphan alt &&
printf "alt\n" >work/f.txt &&
git -C work add f.txt &&
git -C work commit -qm alt &&
if timeout 15 $G -C work http-push "http://127.0.0.1:$P/" alt:main; then echo UNEXPECTED_FF_OK; else echo nonff-rejected; fi &&
timeout 15 $G -C work http-push --force "http://127.0.0.1:$P/" alt:main &&
echo "after-force: $(git -C remote.git rev-parse refs/heads/main)" &&
timeout 15 $G -C work http-push "http://127.0.0.1:$P/" :topic &&
git -C remote.git show-ref &&
git -C remote.git fsck --strict
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work remote.git
exit $rc'

t http.push-locked exit "$http_dav_setup"'
for path in /info/refs /refs/heads/main; do
    echo "$path" >deny
    timeout 15 $G -C work http-push "http://127.0.0.1:$P/" main
    echo "push $path: $?"
    cat denied
    git -C remote.git show-ref
    git -C remote.git count-objects
    cat remote.git/info/refs
done'

# 7. HTTP proxy (http.proxy, http_proxy env, no_proxy, empty http.proxy="", auth, scheme-less)
http_proxy_setup="$http_setup && $http_static_srv"'
cat >proxy_srv.py <<\PY
import base64, http.client, http.server, sys, urllib.parse
portfile, logf, req_auth = sys.argv[1], sys.argv[2], sys.argv[3]
class P(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _handle(self):
        if req_auth:
            want = "Basic " + base64.b64encode(req_auth.encode()).decode()
            if self.headers.get("Proxy-Authorization") != want:
                self.send_response(407)
                self.send_header("Proxy-Authenticate", "Basic realm=\"p\"")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
        u = urllib.parse.urlsplit(self.path)
        open(logf, "a").write(f"{self.command} {u.path}\n")
        cl = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(cl) if cl else None
        conn = http.client.HTTPConnection(u.hostname, u.port or 80)
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in ("proxy-authorization", "proxy-connection", "host")}
        target = u.path + (("?" + u.query) if u.query else "")
        conn.request(self.command, target, body=body, headers=hdrs)
        resp = conn.getresponse()
        data = resp.read()
        self.send_response(resp.status)
        for k, v in resp.getheaders():
            if k.lower() not in ("transfer-encoding", "connection", "content-length"):
                self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True
        conn.close()
    do_GET = _handle
    do_POST = _handle
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), P)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 static_srv.py bare.git sport >/dev/null 2>&1 &
SP=$!
python3 proxy_srv.py pport plog "" >/dev/null 2>&1 &
PP=$!
python3 proxy_srv.py apport aplog "puser:ppass" >/dev/null 2>&1 &
APP=$!
trap "kill $SP $PP $APP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s sport ] && [ -s pport ] && [ -s apport ] && break; sleep .05; done
S=$(cat sport); P=$(cat pport); AP=$(cat apport)'

t http.proxy-invalid-no-proxy-port exact "$http_proxy_setup"'
unset no_proxy
export http_proxy="http://127.0.0.1:$P"
for port in bad 99999 "" +$S; do
    : >plog
    NO_PROXY="127.0.0.1:$port" timeout 15 $G ls-remote "http://127.0.0.1:$S" || exit $?
    cat plog
done'

t http.proxy-http exact "$http_proxy_setup"'
timeout 15 $G -c "http.proxy=http://127.0.0.1:$P" clone -q "http://127.0.0.1:$S" c1 &&
grep -q "GET /info/refs" plog && echo proxy-cfg-ok &&
: >plog &&
http_proxy="http://127.0.0.1:$P" no_proxy= NO_PROXY= timeout 15 $G clone -q "http://127.0.0.1:$S" c2 &&
grep -q "GET /info/refs" plog && echo proxy-env-ok &&
: >plog &&
http_proxy="http://127.0.0.1:$P" no_proxy=127.0.0.1 timeout 15 $G clone -q "http://127.0.0.1:$S" c3 &&
test ! -s plog && echo noproxy-ok &&
: >plog &&
http_proxy="http://127.0.0.1:$P" no_proxy= NO_PROXY= timeout 15 $G -c http.proxy= clone -q "http://127.0.0.1:$S" c4 &&
test ! -s plog && echo empty-proxy-override-ok &&
: >plog &&
timeout 15 $G -c "http.proxy=127.0.0.1:$P" clone -q "http://127.0.0.1:$S" c5 &&
grep -q "GET /info/refs" plog && echo noscheme-proxy-ok &&
timeout 15 $G -c "http.proxy=http://puser:ppass@127.0.0.1:$AP" clone -q "http://127.0.0.1:$S" c6 &&
grep -q "GET /info/refs" aplog && echo auth-proxy-ok &&
git -C c1 fsck --strict && git -C c6 fsck --strict
rc=$?
kill $SP $PP $APP 2>/dev/null; wait $SP $PP $APP 2>/dev/null || true
rm -rf work bare.git c1 c2 c3 c4 c5 c6
exit $rc'

# 8. Cookies: http.cookieFile (Netscape + #HttpOnly_ + expired ignored) and http.saveCookies
http_cookie_setup="$http_setup"' &&
cat >cookie_srv.py <<\PY
import functools, http.server, sys
root, portfile, mode, logf = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        ck = self.headers.get("Cookie", "")
        if "info/refs" in self.path:
            open(logf, "a").write(ck + "\n")
        if mode == "require":
            if "tok=secret" not in ck or "old=dead" in ck:
                self.send_response(403); self.send_header("Content-Length", "0"); self.end_headers(); return
            super().do_GET()
        elif mode in ("set", "controls"):
            if "info/refs" in self.path:
                data = open(f"{root}/info/refs", "rb").read()
                self.send_response(200)
                if mode == "controls":
                    self.send_header("Set-Cookie", "bad=tab\tvalue; Path=/")
                self.send_header("Set-Cookie", "sid=xyz99; Path=/; Max-Age=3600")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            else:
                super().do_GET()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
'

t http.cookie-controls exact "$http_cookie_setup"'
python3 cookie_srv.py bare.git port controls log >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
printf "127.0.0.1\tFALSE\t/\tFALSE\t0\tsess\tstart\rX-Injected: yes\n" >jar
timeout 15 $G -c "http.cookieFile=$PWD/jar" -c http.saveCookies=true ls-remote "http://127.0.0.1:$(cat port)" &&
cat log &&
awk -F "\t" "!/^#/ && NF {print NF, \$6, \$7}" jar | sort'

t http.cookies exact "$http_cookie_setup"'
python3 cookie_srv.py bare.git p1 require log1 >/dev/null 2>&1 &
SP1=$!
python3 cookie_srv.py bare.git p2 set log2 >/dev/null 2>&1 &
SP2=$!
trap "kill $SP1 $SP2 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s p1 ] && [ -s p2 ] && break; sleep .05; done
P1=$(cat p1); P2=$(cat p2)
printf "# Netscape HTTP Cookie File\n#HttpOnly_127.0.0.1\tFALSE\t/\tFALSE\t0\ttok\tsecret\n127.0.0.1\tFALSE\t/\tFALSE\t100\told\tdead\n" >cookies.txt &&
timeout 15 $G -c "http.cookieFile=$PWD/cookies.txt" clone -q "http://127.0.0.1:$P1" c1 &&
cat log1 &&
timeout 15 $G -c "http.cookieFile=$PWD/jar.txt" -c http.saveCookies=true clone -q "http://127.0.0.1:$P2" c2 &&
grep -q "sid" jar.txt && grep -q "xyz99" jar.txt && echo saved-cookie-ok &&
timeout 15 $G -c "http.cookieFile=$PWD/jar.txt" ls-remote "http://127.0.0.1:$P2" >/dev/null &&
tail -n 1 log2 &&
git -C c1 fsck --strict && git -C c2 fsck --strict
rc=$?
kill $SP1 $SP2 2>/dev/null; wait $SP1 $SP2 2>/dev/null || true
rm -rf work bare.git c1 c2
exit $rc'

# 9. Per-URL http.<url>.* specificity (extraHeader, userAgent, path & port matching)
t http.per-url-config exact "$http_setup"' &&
mkdir repos && cp -a bare.git repos/a.git && cp -a bare.git repos/b.git &&
cat >url_srv.py <<\PY
import functools, http.server, sys
root, portfile, logf = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        if "info/refs" in self.path:
            p = self.path.split("?")[0]
            ua = self.headers.get("User-Agent", "")
            xg = self.headers.get("X-G", "")
            xa = self.headers.get("X-A", "")
            xb = self.headers.get("X-B", "")
            open(logf, "a").write(f"{p}|UA={ua}|XG={xg}|XA={xa}|XB={xb}\n")
        super().do_GET()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 url_srv.py repos port log >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
cat >cfg <<EOF
[http]
	userAgent = global-ua
	extraHeader = X-G: 1
[http "http://127.0.0.1:$P/a.git"]
	userAgent = ua-a
	extraHeader = X-A: yes
[http "http://127.0.0.1:$P/b.git"]
	userAgent = ua-b
	extraHeader =
	extraHeader = X-B: only
EOF
GIT_CONFIG_GLOBAL="$PWD/cfg" timeout 15 $G ls-remote "http://127.0.0.1:$P/a.git" >/dev/null &&
GIT_CONFIG_GLOBAL="$PWD/cfg" timeout 15 $G ls-remote "http://127.0.0.1:$P/b.git" >/dev/null &&
cat log
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git repos
exit $rc'

if command -v openssl >/dev/null; then

# A complete response can end at its declared length. Only an EOF-delimited
# response needs a TLS close_notify. Exercise DNS and IP connections.
http_tls_framing="$http_setup"' &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 2 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null &&
cat >framing.py <<\PY
import http.server, ssl
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        mode = self.path.split("/")[1]
        name = "info/refs" if "/info/refs" in self.path else "HEAD"
        data = open("bare.git/" + name, "rb").read()
        self.send_response(200)
        self.send_header("Connection", "close")
        if mode == "length":
            self.send_header("Content-Length", str(len(data)))
        if mode == "chunked":
            self.send_header("Transfer-Encoding", "chunked")
            data = b"%x\r\n" % len(data) + data + b"\r\n0\r\n\r\n"
        self.end_headers()
        self.wfile.write(data)
        if mode == "clean":
            self.connection.settimeout(3)
            try: self.connection.unwrap()
            except OSError: pass
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("c.pem", "k.pem")
server.socket = ctx.wrap_socket(server.socket, server_side=True)
open("port", "w").write(str(server.server_port))
server.serve_forever()
PY
python3 framing.py >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 100); do [ -s port ] && break; sleep .05; done
P=$(cat port) || exit 1
unset GIT_SSL_NO_VERIFY'

t http.tls-framing exit "$http_tls_framing"'
for host in localhost 127.0.0.1; do
    for mode in length chunked clean abrupt; do
        timeout 30 $G -c "http.sslCAInfo=$PWD/c.pem" ls-remote "https://$host:$P/$mode"
        echo "$host $mode $?"
    done
done'

t http.tls-no-verify exit "$http_tls_framing"'
url="https://localhost:$P/length"
timeout 30 $G ls-remote "$url"
echo "unset $?"
for value in 0 false "" 1; do
    GIT_SSL_NO_VERIFY="$value" timeout 30 $G -c http.sslVerify=true ls-remote "$url"
    echo "defined [$value] $?"
done'


# 10. HTTPS IP-in-SAN (accepts matching IP SAN, rejects missing/wrong IP SAN)
t http.tls-ip-san exit "$http_setup"' &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=Test CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" 2>/dev/null &&
mkcert() {
    printf "subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n" "$2" >"$1.cnf"
    openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=localhost" 2>/dev/null &&
    openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -out "$1.pem" -days 2 -extfile "$1.cnf" 2>/dev/null
} &&
mkcert ipok "DNS:localhost,IP:127.0.0.1" &&
mkcert ipbad "DNS:localhost,IP:127.0.0.2" &&
cat >https_srv.py <<\PY
import functools, http.server, ssl, sys
root, cert, key, portfile = sys.argv[1:5]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 https_srv.py bare.git ipok.pem ipok.key p_ok >/dev/null 2>&1 &
SP1=$!
python3 https_srv.py bare.git ipbad.pem ipbad.key p_bad >/dev/null 2>&1 &
SP2=$!
trap "kill $SP1 $SP2 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s p_ok ] && [ -s p_bad ] && break; sleep .05; done
POK=$(cat p_ok); PBAD=$(cat p_bad)
timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" clone -q "https://127.0.0.1:$POK" c_ok &&
git -C c_ok show-ref && git -C c_ok fsck --strict &&
if timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" clone -q "https://127.0.0.1:$PBAD" c_bad 2>/dev/null; then echo UNEXPECTED_BAD_IP_OK; else echo bad-ip-rejected; fi
rc=$?
kill $SP1 $SP2 2>/dev/null; wait $SP1 $SP2 2>/dev/null || true
rm -rf work bare.git c_ok c_bad
exit $rc'

# 11. http.sslVersion & GIT_SSL_VERSION against TLS 1.2-only and TLS 1.3-only servers
t http.tls-ssl-version exit "$http_setup"' &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 2 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null &&
cat >ver_srv.py <<\PY
import functools, http.server, ssl, sys
root, cert, key, ver, portfile = sys.argv[1:6]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
if ver == "1.2":
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.maximum_version = ssl.TLSVersion.TLSv1_2
elif ver == "1.3":
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.maximum_version = ssl.TLSVersion.TLSv1_3
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 ver_srv.py bare.git c.pem k.pem 1.2 p12 >/dev/null 2>&1 &
S12=$!
python3 ver_srv.py bare.git c.pem k.pem 1.3 p13 >/dev/null 2>&1 &
S13=$!
trap "kill $S12 $S13 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s p12 ] && [ -s p13 ] && break; sleep .05; done
P12=$(cat p12); P13=$(cat p13)
timeout 15 $G -c "http.sslCAInfo=$PWD/c.pem" -c http.sslVersion=tlsv1.2 ls-remote "https://localhost:$P12" >/dev/null && echo s12-v12-ok &&
if timeout 15 $G -c "http.sslCAInfo=$PWD/c.pem" -c http.sslVersion=tlsv1.3 ls-remote "https://localhost:$P12" >/dev/null 2>&1; then echo UNEXPECTED; else echo s12-v13-fail; fi &&
timeout 15 $G -c "http.sslCAInfo=$PWD/c.pem" -c http.sslVersion=tlsv1.2 ls-remote "https://localhost:$P13" >/dev/null && echo s13-v12-ok &&
timeout 15 $G -c "http.sslCAInfo=$PWD/c.pem" -c http.sslVersion=tlsv1.3 ls-remote "https://localhost:$P13" >/dev/null && echo s13-v13-ok &&
if GIT_SSL_VERSION=tlsv1.3 timeout 15 $G -c "http.sslCAInfo=$PWD/c.pem" -c http.sslVersion=tlsv1.2 ls-remote "https://localhost:$P12" >/dev/null 2>&1; then echo UNEXPECTED; else echo env-override-fail; fi
rc=$?
kill $S12 $S13 2>/dev/null; wait $S12 $S13 2>/dev/null || true
rm -rf work bare.git
exit $rc'

# 12. Mutual TLS: http.sslCert & http.sslKey (ECDSA, RSA, combined PEM, env, untrusted rejected)
t http.tls-client-cert exit "$http_setup"' &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=Test CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" 2>/dev/null &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout badca.key -out badca.pem -days 2 -subj "/CN=Bad CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign" 2>/dev/null &&
printf "subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n" >srv.cnf &&
openssl req -newkey rsa:2048 -nodes -keyout srv.key -out srv.csr -subj "/CN=localhost" 2>/dev/null &&
openssl x509 -req -in srv.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out srv.pem -days 2 -extfile srv.cnf 2>/dev/null &&
printf "basicConstraints=CA:FALSE\nextendedKeyUsage=clientAuth\n" >cli.cnf &&
openssl ecparam -name prime256v1 -genkey -noout -out cli_ec.key 2>/dev/null &&
openssl req -new -key cli_ec.key -out cli_ec.csr -subj "/CN=client-ec" 2>/dev/null &&
openssl x509 -req -in cli_ec.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out cli_ec.pem -days 2 -extfile cli.cnf 2>/dev/null &&
openssl req -newkey rsa:2048 -nodes -keyout cli_rsa.key -out cli_rsa.csr -subj "/CN=client-rsa" 2>/dev/null &&
openssl x509 -req -in cli_rsa.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out cli_rsa.pem -days 2 -extfile cli.cnf 2>/dev/null &&
cat cli_ec.pem cli_ec.key >cli_combined.pem &&
openssl ecparam -name prime256v1 -genkey -noout -out cli_bad.key 2>/dev/null &&
openssl req -new -key cli_bad.key -out cli_bad.csr -subj "/CN=client-bad" 2>/dev/null &&
openssl x509 -req -in cli_bad.csr -CA badca.pem -CAkey badca.key -CAcreateserial -out cli_bad.pem -days 2 -extfile cli.cnf 2>/dev/null &&
cat >mtls_srv.py <<\PY
import functools, http.server, ssl, sys
root, cert, key, ca, portfile = sys.argv[1:6]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
ctx.load_verify_locations(cafile=ca)
ctx.verify_mode = ssl.CERT_REQUIRED
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 mtls_srv.py bare.git srv.pem srv.key ca.pem port >/dev/null 2>&1 &
SP=$!; trap "kill $SP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s port ] && break; sleep .05; done
P=$(cat port)
if timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" clone -q "https://localhost:$P" c0 2>/dev/null; then echo UNEXPECTED; else echo nocert-rejected; fi &&
timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" -c "http.sslCert=$PWD/cli_ec.pem" -c "http.sslKey=$PWD/cli_ec.key" clone -q "https://localhost:$P" c_ec &&
git -C c_ec fsck --strict && echo ec-ok &&
timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" -c "http.sslCert=$PWD/cli_rsa.pem" -c "http.sslKey=$PWD/cli_rsa.key" clone -q "https://localhost:$P" c_rsa &&
git -C c_rsa fsck --strict && echo rsa-ok &&
timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" -c "http.sslCert=$PWD/cli_combined.pem" clone -q "https://localhost:$P" c_comb &&
git -C c_comb fsck --strict && echo combined-ok &&
GIT_SSL_CERT="$PWD/cli_ec.pem" GIT_SSL_KEY="$PWD/cli_ec.key" timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" ls-remote "https://localhost:$P" >/dev/null && echo env-cert-ok &&
if timeout 15 $G -c "http.sslCAInfo=$PWD/ca.pem" -c "http.sslCert=$PWD/cli_bad.pem" -c "http.sslKey=$PWD/cli_bad.key" ls-remote "https://localhost:$P" >/dev/null 2>&1; then echo UNEXPECTED; else echo badcert-rejected; fi
rc=$?
kill $SP 2>/dev/null; wait $SP 2>/dev/null || true
rm -rf work bare.git c0 c_ec c_rsa c_comb
exit $rc'

# 13. HTTPS CONNECT tunnel through HTTP proxy with custom CA and IP-in-SAN
t http.proxy-https-connect exit "$http_setup"' &&
openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 2 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null &&
cat >https_srv.py <<\PY
import functools, http.server, ssl, sys
root, cert, key, portfile = sys.argv[1:5]
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(H, directory=root))
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
cat >connect_proxy.py <<\PY
import http.server, select, socket, sys
portfile, logf = sys.argv[1], sys.argv[2]
class P(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_CONNECT(self):
        open(logf, "a").write(self.path + "\n")
        host, port = self.path.rsplit(":", 1)
        up = socket.create_connection((host, int(port)))
        self.send_response(200, "Connection Established")
        self.end_headers()
        c = self.connection
        socks = [c, up]
        try:
            while True:
                r, _, _ = select.select(socks, [], [], 10)
                if not r: break
                for s in r:
                    data = s.recv(16384)
                    if not data: return
                    (up if s is c else c).sendall(data)
        finally:
            up.close()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), P)
open(portfile, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 https_srv.py bare.git c.pem k.pem sport >/dev/null 2>&1 &
SP=$!
python3 connect_proxy.py pport plog >/dev/null 2>&1 &
PP=$!
trap "kill $SP $PP 2>/dev/null || true" EXIT
for _ in $(seq 50); do [ -s sport ] && [ -s pport ] && break; sleep .05; done
S=$(cat sport); P=$(cat pport)
timeout 15 $G -c "http.proxy=http://127.0.0.1:$P" -c "http.sslCAInfo=$PWD/c.pem" clone -q "https://127.0.0.1:$S" copy &&
grep -q "127.0.0.1:$S" plog && echo connect-tunnel-ok &&
git -C copy show-ref && git -C copy fsck --strict
rc=$?
kill $SP $PP 2>/dev/null; wait $SP $PP 2>/dev/null || true
rm -rf work bare.git copy
exit $rc'

fi

else
    echo "http: loopback sockets unavailable, skipping HTTP differential checks"
fi
