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

wire_setup="$net_setup"'
git -C source commit -qm second --allow-empty &&
git init -qb main --bare sink'
for v in 0 2; do
    t wire.fetch-stdin-$v exact "$wire_setup"'
    printf "refs/heads/main\nrefs/heads/topic\nrefs/heads/main\n" |
    $G -C sink -c protocol.version='"$v"' fetch-pack --stdin --thin --no-progress ../source HEAD &&
    test ! -e sink/FETCH_HEAD && test -z "$(git -C sink show-ref)" &&
    git -C sink fsck --strict --no-dangling 2>/dev/null && rm -rf sink'
    t wire.fetch-all-$v exact "$wire_setup"'
    $G -C sink -c protocol.version='"$v"' fetch-pack --all --no-progress "file://$PWD/source" &&
    git -C sink cat-file -t "$(git -C source rev-parse v1)" && rm -rf sink'
    t wire.send-stdin-$v exact "$wire_setup"'
    echo topic | $G -C source -c protocol.version='"$v"' send-pack --stdin --atomic --thin ../sink main &&
    git -C sink show-ref && git -C sink fsck --strict && rm -rf sink'
    t wire.fetch-ssh-$v exact "$net_ssh"'
    git init -qb main sink &&
    GIT_SSH_VARIANT=ssh $G -C sink -c protocol.version='"$v"' fetch-pack --upload-pack=custom --no-progress fake:source refs/heads/main &&
    cat log && rm -rf sink'
done
t wire.fetch-missing exact "$wire_setup"'
$G -C sink fetch-pack --no-progress ../source refs/heads/missing'
t wire.fetch-oid exact "$wire_setup"'
$G -C sink fetch-pack --no-progress ../source "$(git -C source rev-parse HEAD)" && rm -rf sink'
t wire.send-dry exact "$wire_setup"'
$G -C source send-pack --dry-run --all ../sink && test -z "$(git -C sink show-ref)"'
t wire.send-force exact "$wire_setup"'
$G -C source send-pack --all ../sink &&
$G -C source send-pack --force ../sink topic:main &&
$G -C source send-pack ../sink :topic &&
git -C sink show-ref && rm -rf sink'
t wire.send-reject exact "$wire_setup"'
git -C source push -q ../sink main &&
$G -C source send-pack ../sink topic:main'
t wire.send-service exact "$wire_setup"'
printf "#!/bin/sh\nexec git-receive-pack \"\$@\"\n" >receive && chmod +x receive &&
$G -C source send-pack --receive-pack=../receive ../sink main &&
git -C sink show-ref && rm -rf sink'
t wire.diag exact '
git init -q &&
$G fetch-pack --diag-url "git://user@[::1]:22/~foo" &&
$G fetch-pack --diag-url "ssh://user@[::1]:22/foo" &&
$G fetch-pack --diag-url "./host:repo"'
t wire.fetch-keep exact "$wire_setup"'
$G -C sink fetch-pack -k --no-progress ../source HEAD >result &&
read kind hash <result && test "$kind" = keep &&
test -f "sink/objects/pack/pack-$hash.keep" &&
git verify-pack "sink/objects/pack/pack-$hash.idx" &&
tail -n +2 result && rm -rf sink'
t wire.fetch-filter exact "$wire_setup"'
$G -C sink fetch-pack --no-progress --filter=blob:limit=0 ../source HEAD && rm -rf sink'

for v in 0 2; do
    for peer in local ssh; do
        if [[ $peer == ssh ]]; then
            setup="$net_ssh"' && git -C source commit --allow-empty -qm second &&
            git init -q --bare -b main sink && export GIT_SSH_VARIANT=ssh && url=fake:source'
        else
            setup="$wire_setup"' && url=../source'
        fi
        t wire.depth-$peer-$v exact "$setup"'
        $G -C sink -c protocol.version='"$v"' fetch-pack --no-progress --depth=1 "$url" refs/heads/main &&
        git -C sink update-ref refs/heads/main "$(git -C source rev-parse main)" &&
        cat sink/shallow && git -C sink rev-list --count main &&
        git -C sink fsck --strict && rm -rf sink'
    done
done

t wire.archive-writer exact "$net_setup"'
printf "0012argument HEAD\n0000" | $G upload-archive--writer source'
t wire.archive-writer-deny exact "$net_setup"'
printf "0013argument HEAD^\n0000" | $G upload-archive--writer source'
t wire.archive-peer exact "$net_setup"'
export PEER=$G &&
printf "#!/bin/sh\nexec \"\$PEER\" upload-archive \"\$@\"\n" >serve && chmod +x serve &&
git archive --exec=./serve --remote=source --prefix=out/ HEAD'
t wire.archive-file exact "$net_setup"'
$G archive --remote="file://$PWD/source" -o a.zip HEAD && cat a.zip'
t wire.archive-ssh exact "$net_setup"'
cat >fake <<\END &&
#!/bin/sh
while test $# -gt 2; do shift; done
exec sh -c "$2"
END
chmod +x fake &&
GIT_SSH="$PWD/fake" GIT_SSH_VARIANT=ssh $G archive --remote=fake:source HEAD file'
t wire.archive-exec exact "$net_setup"'
printf "#!/bin/sh\necho called >&2\nexec git-upload-archive \"\$@\"\n" >serve && chmod +x serve &&
$G archive --remote=source --exec=./serve --format=zip HEAD'
t wire.archive-daemon exact "$net_setup"'
cat >proxy <<\END &&
#!/bin/sh
exec "$PEER" daemon --inetd --export-all --enable=upload-archive --base-path="$PWD"
END
chmod +x proxy && export GIT_PROXY_COMMAND="$PWD/proxy" PEER=$G &&
$G archive --remote=git://fake/source HEAD'

t wire.shell-deny exact '$G shell -c "git config foo.bar injection"'
t wire.shell-trailing exact '$G shell -c "git-upload-pack \x27.\x27; echo unexpected"'
t wire.shell-interactive exact '
mkdir git-shell-commands &&
printf "#!/bin/sh\necho \"\$#|\$1|\$2\"\n" >git-shell-commands/ping &&
chmod +x git-shell-commands/ping &&
export HOME="$PWD" &&
$G shell -c "ping one \"two three\"" &&
printf "ping hi\nexit\n" | $G shell'
t wire.shell-archive exact "$net_setup"'
printf "0012argument HEAD\n0000" | $G shell -c "git-upload-archive $(printf "\\047source\\047")" >wire &&
python3 -c "import sys; b=open(\"wire\",\"rb\").read(); assert b[:12]==b\"0008ACK\\n0000\"; b=b[12:]; exec(\"while b[:4] != b\\x270000\\x27:\\n n=int(b[:4],16); sys.stdout.buffer.write(b[5:n]); b=b[n:]\")"'

t wire.ext-denied exact '$G ls-remote "ext::false"'
t wire.ext exact "$net_setup"'
cat >bridge <<\END &&
#!/bin/sh
test "$1" = "$GIT_EXT_SERVICE_NOPREFIX" && test "$2" = "$GIT_EXT_SERVICE" &&
test "$3" = "a b%" && exec "$PEER" "$1" source
END
chmod +x bridge && export PEER=$G &&
$G -c protocol.ext.allow=user ls-remote "ext::./bridge %s %S a% b%%"'
for target in example::source example://source; do
    label=${target//:/-}; t "wire.helper-${label//\//}" exact "$net_setup"'
    cat >git-remote-example <<\END &&
#!/bin/sh
read cmd && test "$cmd" = capabilities &&
printf "connect\\n\\n" &&
read cmd && test "$cmd" = "connect git-upload-pack" &&
echo && exec "$PEER" upload-pack source
END
    chmod +x git-remote-example && export PEER=$G PATH="$PWD:$PATH" &&
    $G ls-remote '"$target"
done
t wire.fd exact "$net_setup"'
python3 - "$G" <<\PY
import subprocess, sys
with subprocess.Popen([sys.argv[1], "upload-pack", "source"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as peer:
    fds = peer.stdout.fileno(), peer.stdin.fileno()
    subprocess.run([sys.argv[1], "ls-remote", "fd::%d,%d/info" % fds], pass_fds=fds, check=True, timeout=10)
PY'
t wire.ext-base exact "$net_setup"'
cat >bridge <<\END &&
#!/bin/sh
exec "$PEER" daemon --inetd --export-all --base-path="$PWD" --interpolated-path="$PWD/%H%D" "$PWD"
END
chmod +x bridge && export PEER=$G &&
$G -c protocol.ext.allow=user ls-remote "ext::./bridge %G/source"'
