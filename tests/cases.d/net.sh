net_setup='
git init -qb main source &&
echo hello >source/file &&
git -C source add file &&
git -C source commit -qm initial &&
git -C source tag -am release v1 &&
git -C source branch topic'
net_ssh="$net_setup"'
export NET_SRC="$PWD/source" GIT_SSH="$PWD/fake" NET_LOG="$PWD/log" &&
cat >fake <<\END &&
#!/bin/sh
printf "%s|%s\n" "$GIT_PROTOCOL" "$*" >>"$NET_LOG"
if test "$1" = -G; then exit 0; fi
while test $# -gt 1; do shift; done
exec git-upload-pack "$NET_SRC" 2>/dev/null
END
chmod +x fake'
for v in ssh plink putty tortoiseplink auto; do
    t "net.ssh-$v" exact "$net_ssh"' &&
    GIT_SSH_VARIANT='"$v"' $G clone -q -4 "ssh://a@fake:42/~/a%27b!" copy &&
    cat log && git -C copy show-ref && git -C copy fsck && rm -rf copy'
done
t net.simple exact "$net_ssh"' && GIT_SSH_VARIANT=simple $G ls-remote --symref u@fake:source && cat log'
t net.command exact "$net_ssh"' && GIT_SSH_COMMAND="\"$PWD/fake\" -v" GIT_SSH_VARIANT=ssh $G ls-remote fake:source && cat log'
t net.config exact "$net_ssh"' && $G -c ssh.variant=ssh -c core.sshCommand="\"$PWD/fake\" -v" clone -6 -q ssh://u@[::1]:2222/source copy && cat log && rm -rf copy'
for v in 0 1 2; do
    t "net.exchange-$v" exact "$net_setup"'
    cat >fake <<\END &&
#!/bin/sh
while test $# -gt 2; do shift; done
exec sh -c "$2"
END
    chmod +x fake &&
    export GIT_SSH="$PWD/fake" GIT_SSH_VARIANT=ssh &&
    $G -c protocol.version='"$v"' clone -q fake:"$PWD/source" copy &&
    git -C source commit --allow-empty -qm next &&
    (cd copy && $G fetch -q && git show-ref) &&
    git init -q --bare -b main sink &&
    (cd source && $G push -q --atomic fake:"$PWD/../sink" main topic) &&
    git -C sink show-ref && git -C sink fsck && rm -rf copy sink'
done
t net.deny-env exact "$net_setup"' && GIT_ALLOW_PROTOCOL=ssh $G ls-remote source'
t net.deny-user exact "$net_setup"' && GIT_PROTOCOL_FROM_USER=0 $G -c protocol.file.allow=user ls-remote source'
t net.daemon-denied exact '
git init -q --bare x && printf "001egit-upload-pack /x\0host=a\0" | $G daemon --inetd --base-path="$PWD"'
t net.daemon-disabled exact '
git init -q --bare x && printf "001egit-upload-pack /x\0host=a\0" | $G daemon --inetd --base-path="$PWD" --export-all --disable=upload-pack --informative-errors'
t net.daemon-refs exact "$net_setup"' &&
touch source/.git/git-daemon-export-ok &&
python3 "$HERE/net_wire.py" daemon-v2 | $G daemon --inetd --base-path="$PWD" >result &&
python3 -c "print(open(\"result\",\"rb\").read().split(b\"0000\",1)[1])"'
t net.daemon-receive exact "$net_setup"' &&
git init -qb main --bare sink &&
git -C sink config daemon.receivepack true &&
python3 "$HERE/net_wire.py" daemon-push | $G daemon --inetd --base-path="$PWD" --export-all >result &&
git -C sink show-ref && git -C sink fsck --strict && rm -rf sink'
net_cgi='export GIT_HTTP_EXPORT_ALL=1 GIT_PROJECT_ROOT="$PWD" REQUEST_METHOD=POST'
t net.cgi-v2 exact "$net_setup && $net_cgi"' &&
export PATH_INFO=/source/git-upload-pack CONTENT_TYPE=application/x-git-upload-pack-request HTTP_GIT_PROTOCOL=version=2 &&
python3 "$HERE/net_wire.py" refs | $G http-backend'
for coding in identity gzip; do
    t net.cgi-$coding exact "$net_setup && $net_cgi"' &&
    git init -q --bare -b main sink && git -C sink config http.receivepack true &&
    export PATH_INFO=/sink/git-receive-pack CONTENT_TYPE=application/x-git-receive-pack-request HTTP_CONTENT_ENCODING='"$coding"' &&
    python3 "$HERE/net_wire.py" push >request &&
    if test "$HTTP_CONTENT_ENCODING" = gzip; then gzip -c request >compressed && mv compressed request; fi &&
    export CONTENT_LENGTH=$(wc -c <request) && echo ignored >>request &&
    $G http-backend <request && git -C sink show-ref && git -C sink fsck --strict && rm -rf sink'
done
t net.cgi-disabled exit "$net_setup && $net_cgi"' &&
REQUEST_METHOD=GET PATH_INFO=/source/info/refs QUERY_STRING=service=git-receive-pack $G http-backend 2>/dev/null'
t net.cgi-adv exact "$net_setup && $net_cgi"' &&
REQUEST_METHOD=GET PATH_INFO=/source/info/refs QUERY_STRING=service=git-upload-pack $G http-backend >result &&
head -c 206 result'
if python3 "$HERE/net_loopback.py" port >/dev/null; then
    for mode in git http redirect auth; do
        for v in 0 2; do
            for peers in 'git $G' '$G git' '$G $G'; do
                t "net.$mode-$v-${peers// /-}" exact "$net_setup"' &&
                python3 "$HERE/net_loopback.py" '"$mode $peers $v"' && rm -rf sink copy'
            done
        done
    done
else
    echo "net: loopback sockets unavailable, skipping TCP interoperability checks"
fi
t net.credential-chain exact '
printf "url=https://a.example.com/repo/sub\n" |
$G -c credential.https://a.example.com.username=alice -c "credential.https://*.example.com.useHttpPath=true" -c "credential.helper=!f() { cat >/dev/null; echo password=example; }; f" credential fill'
t net.credential-store exact '
printf "protocol=https\nhost=example.com:80\nusername=u @\npassword=p:/+\npath=folder/x y\n" |
$G credential-store --file=store store &&
cat store && stat -c %a store &&
printf "protocol=https\nhost=example.com:80\n" | $G credential-store --file store get &&
printf "protocol=https\nhost=example.com:80\npassword=wrong\n" | $G credential-store --file store erase && cat store'
t net.credential-roundtrip exact '
printf "url=https://u:p@example.com/a\n" | $G -c "credential.helper=store --file=store" credential approve &&
cat store && printf "url=https://example.com/b\n" | $G -c "credential.helper=store --file=store" credential fill &&
printf "url=https://example.com\n" | $G -c "credential.helper=store --file=store" credential reject &&
test ! -s store'
t net.credential-missing exact 'printf "host=local\n" | $G credential fill'
t net.credential-quit exact '
printf "host=local\nprotocol=https\n" | $G -c "credential.helper=!f() { cat >/dev/null; echo quit=1; }; f" credential fill'
t net.ssh-bracket-port exact "$net_ssh"' && GIT_SSH_VARIANT=ssh $G ls-remote "[host:42]:source" && cat log'
t net.ssh-ipv6 exact "$net_ssh"' && GIT_SSH_VARIANT=ssh $G ls-remote "ssh://u@::1/source" && cat log'
t net.ssh-dash exact "$net_ssh"' && GIT_SSH_VARIANT=simple $G ls-remote "ssh://fake:22/source"'
for v in 0 1 2; do
    for peers in 'git $G' '$G git' '$G $G'; do
        t "net.proxy-$v-${peers// /-}" exact "$net_setup"'
        cat >proxy <<\END &&
#!/bin/sh
test "$1:$2" = 127.0.0.1:9999 || exit 2
exec "$NET_SERVER" daemon --inetd --base-path="$NET_ROOT" --export-all --enable=receive-pack
END
        chmod +x proxy && git init -q --bare -b main sink &&
        export NET_ROOT="$PWD" GIT_PROXY_COMMAND="$PWD/proxy" &&
        set -- '"$peers"' &&
        export NET_SERVER="$2" &&
        net_client() { timeout 10 "$NET_CLIENT" -c protocol.version='"$v"' "$@"; } &&
        NET_CLIENT=$1 && base=git://127.0.0.1:9999 &&
        net_client ls-remote --symref "$base/source" &&
        net_client clone -q "$base/source" copy &&
        git -C source commit --allow-empty -qm next &&
        net_client -C copy fetch -q origin &&
        git -C copy show-ref && git -C copy fsck &&
        net_client -C source push -q --atomic "$base/sink" main topic &&
        git -C sink show-ref && git -C sink fsck --strict && rm -rf copy sink'
    done
done
t net.cgi-chunked exact "$net_setup && $net_cgi"' &&
export PATH_INFO=/source/git-upload-pack CONTENT_TYPE=application/x-git-upload-pack-request HTTP_GIT_PROTOCOL=version=2 &&
python3 "$HERE/net_wire.py" refs >body &&
if test "$G" = git; then
    git http-backend <body
else
    { printf "%x\r\n" "$(wc -c <body)"; cat body; printf "\r\n0\r\n\r\n"; } | HTTP_TRANSFER_ENCODING=chunked $G http-backend
fi'
t net.unborn exact '
git init -q -b custom source &&
$G -c protocol.version=2 clone -q "file://$PWD/source" copy &&
cat copy/.git/HEAD && rm -rf copy'
t net.sha256 exact '
git init -q --object-format=sha256 source &&
$G clone --no-local -q source copy &&
git -C copy rev-parse --show-object-format && rm -rf copy'
