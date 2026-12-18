"""HTTPS front end for git-http-backend, used by tests/tls.sh. Args: ROOT CERT KEY TLSMIN(any|1.2|1.3). Prints its port."""
import http.server, os, ssl, subprocess, sys, urllib.parse
root, cert, key, tlsmin = sys.argv[1:5]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        u = urllib.parse.urlsplit(self.path)
        body = b""
        if self.headers.get("Transfer-Encoding") == "chunked":
            while True:
                n = int(self.rfile.readline(), 16); body += self.rfile.read(n); self.rfile.readline()
                if not n: break
        else:
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        env = dict(os.environ, GIT_PROJECT_ROOT=root, GIT_HTTP_EXPORT_ALL="1", REQUEST_METHOD=self.command,
            PATH_INFO=urllib.parse.unquote(u.path), QUERY_STRING=u.query, CONTENT_LENGTH=str(len(body)),
            CONTENT_TYPE=self.headers.get("Content-Type",""), HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding","identity"),
            HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol",""))
        out = subprocess.run(["/usr/lib/git-core/git-http-backend"], env=env, input=body, capture_output=True, timeout=20).stdout
        head, sep, data = out.partition(b"\r\n\r\n")
        if not sep: return self.send_error(502)
        hd = dict(s.split(": ",1) for s in head.decode().split("\r\n"))
        self.send_response(int(hd.pop("Status","200").split()[0]))
        for k,v in hd.items(): self.send_header(k,v)
        self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    do_POST = do_GET
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)
if tlsmin == "1.3": ctx.minimum_version = ssl.TLSVersion.TLSv1_3
if tlsmin == "1.2": ctx.maximum_version = ssl.TLSVersion.TLSv1_2
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print(srv.server_port, flush=True)
srv.serve_forever()
