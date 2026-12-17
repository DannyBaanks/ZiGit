"""Run a smart HTTP CGI or git daemon interop check on IPv4 loopback."""
import http.server
import os
import socket
import subprocess
import sys
import threading
import urllib.parse


# A preconnected idle client must not block the next redirect or RPC.
HTTPServer = http.server.ThreadingHTTPServer

class CGI(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path.startswith("/redirect/"):
            self.send_response(301)
            self.send_header("Location", self.path[len("/redirect"):])
            self.end_headers()
            return
        if url.path.startswith("/auth/"):
            if self.headers.get("Authorization") != "Basic dTpw":
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="local"')
                self.end_headers()
                return
            url = url._replace(path=url.path[len("/auth"):])
        if self.headers.get("X-Net-Test") != "yes":
            return self.send_error(403)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.headers.get("Transfer-Encoding") == "chunked":
            while True:
                n = int(self.rfile.readline(), 16)
                body += self.rfile.read(n)
                self.rfile.readline()
                if not n:
                    break
        env = dict(os.environ, GIT_PROJECT_ROOT=os.getcwd(), GIT_HTTP_EXPORT_ALL="1",
                   REQUEST_METHOD=self.command, PATH_INFO=urllib.parse.unquote(url.path),
                   QUERY_STRING=url.query, CONTENT_LENGTH=str(len(body)),
                   CONTENT_TYPE=self.headers.get("Content-Type", ""),
                   HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", "identity"),
                   HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol", ""))
        output = subprocess.check_output([backend, "http-backend"], env=env, input=body, timeout=10)
        head, sep, data = output.partition(b"\r\n\r\n")
        if not sep:
            return self.send_error(502)
        headers = dict(s.split(": ", 1) for s in head.decode().split("\r\n"))
        self.send_response(int(headers.pop("Status", "200").split()[0]))
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_POST = do_GET


def exercise(base):
    def command(*args):
        subprocess.run(args, check=True, timeout=15, stderr=subprocess.PIPE)

    args = [client, "-c", "protocol.version=" + version, "-c", "http.extraHeader=X-Net-Test: yes"]
    if mode == "auth":
        args += ["-c", "credential.helper=!f() { echo username=u; echo password=p; }; f"]
    source = base + "/source"
    command(*args, "ls-remote", "--symref", source)
    command(*args, "clone", "-q", source, "copy")
    command("git", "-C", "source", "commit", "-qm", "second", "--allow-empty")
    command(*args, "-C", "copy", "fetch", "-q", "origin")
    command("git", "-C", "copy", "show-ref")
    command("git", "-C", "copy", "fsck", "--strict")
    command(*args, "-C", "source", "push", "-q", "--atomic", base + "/sink", "main", "topic")
    command("git", "-C", "sink", "show-ref")
    command("git", "-C", "sink", "fsck", "--strict")


def unused_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


if __name__ == "__main__":
    if sys.argv[1] == "unix":
        import tempfile
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        with tempfile.TemporaryDirectory(dir=os.path.join(root, ".zig-cache")) as tmp:
            os.chdir(tmp)
            try:
                with socket.socket(socket.AF_UNIX) as server, socket.socket(socket.AF_UNIX) as client:
                    server.bind("probe")
                    server.listen()
                    client.connect("probe")
            except PermissionError:
                sys.exit(77)
        sys.exit(0)
    if sys.argv[1] == "port":
        try:
            print(unused_port())
        except PermissionError:
            sys.exit(77)
        sys.exit(0)
    mode, client, backend, version = sys.argv[1:]
    os.environ.update(GIT_TERMINAL_PROMPT="0", no_proxy="127.0.0.1", NO_PROXY="127.0.0.1")
    subprocess.run(["git", "init", "-qb", "main", "--bare", "sink"], check=True)
    subprocess.run(["git", "-C", "sink", "config", "http.receivepack", "true"], check=True)
    if mode == "git":
        port = unused_port()
        with subprocess.Popen([backend, "daemon", "--verbose", "--export-all", "--enable=receive-pack",
                               "--listen=127.0.0.1", f"--port={port}", "--base-path=" + os.getcwd()],
                              stderr=subprocess.PIPE, start_new_session=True) as daemon:
            try:
                assert b"Ready to rumble" in daemon.stderr.readline()
                exercise(f"git://127.0.0.1:{port}")
            finally:
                os.killpg(daemon.pid, 15)
    else:
        with HTTPServer(("127.0.0.1", 0), CGI) as server:
            thread = threading.Thread(target=server.serve_forever, args=(0.02,))
            thread.start()
            try:
                prefix = "" if mode == "http" else "/" + mode
                exercise(f"http://127.0.0.1:{server.server_port}{prefix}")
            finally:
                server.shutdown()
                thread.join()
