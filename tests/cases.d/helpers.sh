# Standalone helpers have their own entry point and are invoked by their
# dashed executable names, just like the files installed in Git's exec-path.
helper_exec() {
    local name=$1
    shift
    if [[ $G == git ]]; then
        git "$name" "$@"
    else
        "$ROOT/helpers/bin/git-$name" "$@"
    fi
}

helpers_test() {
    [[ $1 =~ $FILTER ]] || return 0
    if [[ ! -x $ROOT/helpers/bin/remote-helper ]]; then
        zig build --build-file "$HERE/../src/remote_helper_build.zig" \
            --cache-dir "$HERE/../.zig-cache" --prefix "$ROOT/helpers" || exit 1
    fi
    t "$@"
}

for helper_name in remote-ext remote-fd; do
    helpers_test "helpers.$helper_name-usage" exact 'helper_exec "$helper_name" -h'
    helpers_test "helpers.$helper_name-cap" exact 'printf "capabilities\ncapabilities\r\n" | helper_exec "$helper_name" origin 3,4/path'
    helpers_test "helpers.$helper_name-bad" exact 'printf "unexpected\n" | helper_exec "$helper_name" origin 3,4'
done
helpers_test helpers.ext-cap exact '
printf "capabilities\nconnect git-upload-pack\n" |
helper_exec remote-ext origin "echo %s %S 100%% two% words"
'
helpers_test helpers.ext-env exact '
printf "#!/bin/sh\necho \"\$GIT_EXT_SERVICE \$GIT_EXT_SERVICE_NOPREFIX\"\n" >env &&
chmod +x env && printf "connect git-receive-pack\n" | helper_exec remote-ext origin ./env
'
helpers_test helpers.ext-request exact '
printf "connect git-upload-pack\n" | helper_exec remote-ext origin "cat %G/repo% name %Vhost"
'
helpers_test helpers.ext-invalid exact '
printf "connect git-upload-pack\n" | helper_exec remote-ext x "cat bad%G"
'
helpers_test helpers.ext-incomplete exact '
printf "connect git-upload-pack\n" | helper_exec remote-ext x "cat %"
'
helpers_test helpers.ext-exit exact 'printf "connect git-upload-pack\n" | helper_exec remote-ext x false'
helpers_test helpers.fd-invalid exact 'helper_exec remote-fd x "3,4,5" </dev/null'

# Send binary data only after the connect acknowledgement. Both directions
# must make progress before the caller closes its side of the connection.
for helper_mode in ext fd; do
    helpers_test "helpers.$helper_mode-duplex" exact '
    if [[ $G == git ]]; then cmd=(git remote-$helper_mode); else cmd=("$ROOT/helpers/bin/git-remote-$helper_mode"); fi
    python3 - "$helper_mode" "${cmd[@]}" <<"PY"
import os, socket, subprocess, sys
a, b = socket.socketpair()
a.settimeout(5)
mode = sys.argv[1]
arg = "cat" if mode == "ext" else str(b.fileno()) + "/repo"
with subprocess.Popen(sys.argv[2:] + ["x",arg], pass_fds=(b.fileno(),),
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
    b.close()
    import signal
    signal.alarm(10)
    p.stdin.write(b"capabilities\nconnect git-upload-pack\n")
    p.stdin.flush()
    assert p.stdout.read(11) == b"*connect\n\n\n"
    payload = b"ab\x00cd\n"
    p.stdin.write(payload)
    p.stdin.flush()
    if mode == "fd":
        assert a.recv(len(payload),socket.MSG_WAITALL) == payload
        os.write(a.fileno(),payload)
        a.close()
    assert p.stdout.read(len(payload)) == payload
    p.stdin.close()
    assert p.wait(timeout=5) == 0
    print(payload)
PY
    if test $? != 0; then echo "failed-$G"; exit 1; fi'
done

for scheme in http https ftp ftps; do
    helpers_test "helpers.remote-$scheme" exact '
    printf "%s\n" capabilities "option progress true" "option verbosity 2" "option cloning false" \
        "option object-format" "option dry-run false" "option check-connectivity true" \
        "option atomic true" "option depth 5" "option progress wrong" "option depth bad" \
        "option unknown true" "" | helper_exec "remote-$scheme" origin "$scheme://example.invalid/project"'
done
helpers_test helpers.http-usage exact 'helper_exec remote-http'
helpers_test helpers.http-noscheme exact 'helper_exec remote-https -h'
helpers_test helpers.http-bad exact 'echo bogus | helper_exec remote-http x https://example.invalid'
helpers_test helpers.http-config exact '
git init -q && git remote add origin https://example.invalid/repo &&
printf "capabilities\n\n" | helper_exec remote-http origin'
helpers_test helpers.http-bad-format exact '
printf "option object-format unknown\n" | helper_exec remote-http x http://example.invalid'
helpers_test helpers.http-get-invalid exact '
printf "get file:///unavailable result\n" | helper_exec remote-http x http://example.invalid'

# The pre-push hook belongs to porcelain push. Direct send-pack does not
# invoke it, even when the hook is executable and rejects the same refspec.
t helpers.send-pack-hook exact '
git init -q && git commit -qm initial --allow-empty && git init --bare -q sink &&
printf "#!/bin/sh\ncat >ran\nexit 1\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push &&
$G send-pack sink HEAD:refs/heads/master && test ! -e ran &&
git -C sink show-ref && git -C sink fsck --strict &&
git commit -qm next --allow-empty &&
! $G push sink HEAD:refs/heads/master && cat ran &&
git -C sink show-ref && rm -rf sink'

# The shell implementation uses a PID as the cache directory name. Keep
# every mapped object and compare its contents under a stable directory.
helpers_cache() {
    local cache
    for cache in .git/subtree-cache/[0-9]*; do
        mv "$cache" ".git/subtree-cache/$1" || return 1
    done
    find ".git/subtree-cache/$1" -type f -print0 | sort -z | xargs -0 cat
}

helpers_history='
git init -q && mkdir -p lib/sub &&
echo first >lib/sub/f && git add lib && git commit -qm initial &&
echo outside >g && git add g && git commit -qm outside &&
echo last >>lib/sub/f && git commit -qam last'
helpers_test helpers.pickaxe exact "$helpers_history"' &&
helper_exec pickaxe lib/sub/f &&
helper_exec pickaxe --line-porcelain -L 2,2 HEAD -- lib/sub/f'
helpers_test helpers.subtree-split exact "$helpers_history"' &&
helper_exec subtree split -q --prefix=lib/sub/ -b extracted && helpers_cache first &&
git log --format="%H %P %s" extracted &&
git ls-tree -r extracted && git fsck --strict &&
helper_exec subtree split -q -P lib --annotate="[lib] " HEAD~1 && helpers_cache second'
helpers_test helpers.subtree-missing exact "$helpers_history"' && helper_exec subtree split -q -P nowhere'
helpers_test helpers.subtree-revision exact "$helpers_history"' && helper_exec subtree split -q -P lib bogus'

for helper_flag in "" "--squash"; do
    helpers_test "helpers.subtree-add$helper_flag" exact "$helpers_history"' &&
    helper_exec subtree add -P vendor/project $helper_flag HEAD~2 &&
    cat vendor/project/lib/sub/f && git diff --exit-code && git diff --cached --exit-code &&
    git cat-file commit HEAD && git cat-file commit HEAD^2 && git rev-parse ORIG_HEAD &&
    git fsck --strict'
done
helpers_test helpers.subtree-dirty exact "$helpers_history"' &&
echo edit >>g && helper_exec subtree add -P vendor HEAD~1'
helpers_test helpers.subtree-existing exact "$helpers_history"' && helper_exec subtree add -P lib HEAD~1'

for scheme in http https ftp ftps; do
    helpers_test "helpers.$scheme-invalid-port" exact '
    printf "capabilities\nlist\n\n" | helper_exec "remote-$scheme" x "$scheme://localhost:bad/repo"'
done

# Exercise a real Git server, including packet framing and negotiation EOF.
helpers_test helpers.ext-upload-pack exact '
git init -q && git commit -qm base --allow-empty &&
if [[ $G == git ]]; then cmd=(git remote-ext); else cmd=("$ROOT/helpers/bin/git-remote-ext"); fi
python3 - "${cmd[@]}" <<"PY"
import os, signal, subprocess, sys
signal.alarm(30)
cmd = sys.argv[1:] + ["origin", "git-upload-pack ."]
with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
    p.stdin.write(b"connect git-upload-pack\n")
    p.stdin.flush()
    assert p.stdout.readline() == b"\n"
    refs = []
    while True:
        size = int(p.stdout.read(4),16)
        if not size:
            break
        assert size >= 4
        refs.append(p.stdout.read(size-4))
    assert any(b"refs/heads/master" in line for line in refs)
    p.stdin.write(b"0000")
    p.stdin.close()
    assert p.stdout.read() == b""
    assert p.wait(timeout=10) == 0
    print(refs)
PY
if test $? != 0; then echo "failed-$G"; exit 1; fi'

# helpers.http-live: real git remote-http answers 403 from this loopback CGI, so there is no oracle; NOT_DEMONSTRATED.

helpers_join='
git init -qb main &&
echo host >host && git add host && git commit -qm host &&
git checkout -q --orphan lib && git rm -q -f host &&
echo base >lib && git add lib && git commit -qm base &&
echo new >>lib && git commit -qam new && git checkout -q main &&
helper_exec subtree add -q -P sub lib~1'
helpers_test helpers.subtree-join exact "$helpers_join"' &&
helper_exec subtree split -P sub && helpers_cache imported &&
helper_exec subtree merge -q -P sub -m pull lib &&
git cat-file commit HEAD && cat sub/lib &&
helper_exec subtree split -q -P sub && helpers_cache merged &&
git fsck --strict'
helpers_test helpers.subtree-push exact "$helpers_history"' &&
git init --bare -qb main sink &&
helper_exec subtree push -q -P lib sink main &&
helpers_cache sent && git -C sink show-ref && git -C sink fsck --strict &&
git -C sink ls-tree -r main && rm -rf sink'
helpers_test helpers.subtree-pull exact '
git init -qb main && echo host >host && git add host && git commit -qm host &&
git checkout -q --orphan lib && git rm -q -f host &&
echo base >lib && git add lib && git commit -qm base && git branch first &&
echo new >>lib && git commit -qam new && git checkout -q main &&
helper_exec subtree add -P sub . first &&
git cat-file commit HEAD && cat .git/FETCH_HEAD &&
helper_exec subtree pull -P sub -m imported . lib &&
git cat-file commit HEAD && cat sub/lib && cat .git/FETCH_HEAD &&
git fsck --strict'

helpers_test helpers.subtree-repeat-push exact "$helpers_history"' &&
git init --bare -qb main sink &&
helper_exec subtree push -q -P lib sink main && helpers_cache first &&
helper_exec subtree push -q -P lib sink main && helpers_cache second &&
git -C sink show-ref && git -C sink fsck --strict'
helpers_test helpers.subtree-prefix-file exact "$helpers_history"' &&
helper_exec subtree split -q -P g; echo "status=$?"; helpers_cache rejected'
helpers_test helpers.subtree-prefix-notdir exact "$helpers_history"' &&
helper_exec subtree split -q -P g/missing'

# The library may be reachable via another parent before visiting the add.
helpers_test helpers.subtree-shared-parent exact "$helpers_join"' &&
join=$(git rev-parse HEAD) &&
tip=$(git commit-tree HEAD: -p lib -p "$join" -m combine) &&
helper_exec subtree split -P sub "$tip" && helpers_cache shared &&
git rev-parse lib && git fsck --strict'
helpers_test helpers.subtree-duplicate-join exact "$helpers_join"' &&
other=$(git cat-file commit HEAD | sed "1,/^$/d;s/^Add /Other /" |
    git commit-tree HEAD: -p HEAD^1 -p HEAD^2) &&
tip=$(git commit-tree HEAD: -p HEAD -p "$other" -m combine) &&
helper_exec subtree split -P sub "$tip"; echo "status=$?"; helpers_cache duplicate'
helpers_test helpers.subtree-push-refspec exact "$helpers_history"' &&
git init --bare -qb main sink &&
helper_exec subtree push -q -P lib sink HEAD~:main && helpers_cache first &&
helper_exec subtree push -q -P lib sink +HEAD:main && helpers_cache second &&
git -C sink show-ref && git -C sink fsck --strict'
helpers_test helpers.subtree-push-duplicate exact "$helpers_history"' &&
git init --bare -qb main sink && helper_exec subtree push -q -P lib sink main main'
helpers_test helpers.subtree-dangling exact "$helpers_history"' &&
ln -s missing dangling && helper_exec subtree split -q -P dangling'
helpers_test helpers.subtree-loop exact "$helpers_history"' &&
ln -s loop loop && helper_exec subtree split -q -P loop'
