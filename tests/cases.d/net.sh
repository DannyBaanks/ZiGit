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
