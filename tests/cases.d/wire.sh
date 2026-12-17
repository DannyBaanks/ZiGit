# Exercise the loopback CGI handler even on hosts restricted to Unix sockets.
# Keep an idle connection open across discovery and the v2 POST.
t wire.cgi-redirect exact "$net_setup"'
git -C source config transfer.hideRefs refs/heads/topic &&
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$HERE" python3 - "$G" <<"PY"
import http.client, queue, socket, sys, threading
import net_loopback as net
import net_wire

net.backend = sys.argv[1]
# Feed the identical request dispatcher connected streams without binding.
server = object.__new__(net.HTTPServer)
server.RequestHandlerClass = net.CGI
pending = queue.Queue()

def dispatch():
    while (conn := pending.get()) is not None:
        server.process_request(conn, ("127.0.0.1", 1))

class Stream(socket.socket):
    def sendall(self, data):
        while data:
            data = data[net.os.write(self.fileno(), data):]

def connect():
    a, b = socket.socketpair()
    a, b = Stream(socket.AF_UNIX, socket.SOCK_STREAM, 0, fileno=a.detach()), Stream(socket.AF_UNIX, socket.SOCK_STREAM, 0, fileno=b.detach())
    a.settimeout(2)
    pending.put(b)
    return a


def rpc(url, body=None, **extra):
    client = http.client.HTTPConnection("localhost")
    client.sock = connect()
    headers = {"Git-Protocol":"version=2", "X-Net-Test":"yes", **extra}
    client.request("GET" if body is None else "POST", url, body, headers)
    res = client.getresponse()
    data = res.read()
    client.close()
    print(res.status, res.getheader("Location"))
    return data

with connect() as idle:
    thread = threading.Thread(target=dispatch, daemon=True)
    thread.start()
    try:
        url = "/source/info/refs?service=git-upload-pack"
        rpc("/redirect"+url)
        rpc("/auth"+url)
        assert b"version 2" in rpc(url)
        path = "/source/git-upload-pack"
        body = net_wire.request("refs")
        rpc(path, body, **{"Content-Type":"text/plain"})
        data = rpc(path, body, **{"Content-Type":"application/x-git-upload-pack-request"})
        assert b"topic" not in data and b"refs/heads/main" in data
        print(data)
    finally:
        idle.close()
        pending.put(None)
        thread.join()
PY
if test $? != 0; then echo failed-$G; exit 1; fi'

t wire.cache-relative exact '$G credential-cache--daemon relative'
if python3 "$HERE/net_loopback.py" unix; then
    for peers in 'git $G' '$G git' '$G $G'; do
        t "wire.cache-${peers// /-}" exact '
        set -- '"$peers"' &&
        export HOME="$PWD" &&
        printf "protocol=https\nhost=example.org\nusername=name\npassword=one\n" |
            "$1" credential-cache store &&
        test -S .cache/git/credential/socket &&
        echo url=https://example.org | "$2" credential-cache get &&
        echo url=https://name:other@example.org | "$2" credential-cache erase &&
        echo url=https://example.org | "$2" credential-cache get &&
        echo url=https://example.org | "$2" credential-cache erase &&
        echo url=https://example.org | "$1" credential-cache get &&
        "$2" credential-cache exit && test ! -e .cache/git/credential/socket'
    done
fi
