transport_setup='
git init -qb main source &&
echo hello >source/file &&
git -C source add file &&
git -C source commit -qm initial &&
git -C source tag -am release v1 &&
git -C source branch topic'
for version in 0 1 2; do
t transport.upload-v$version exact "$transport_setup"' &&
git -c protocol.version='"$version"' clone -q --upload-pack="$G upload-pack" "file://$PWD/source" copy &&
git -C source commit --allow-empty -qm next &&
git -C copy -c protocol.version='"$version"' fetch -q --upload-pack="$G upload-pack" &&
git -C copy show-ref && git -C copy fsck &&
rm -rf copy'
done
t transport.receive exact "$transport_setup"' &&
git init -q --bare -b main sink &&
git -C source push -q --atomic --receive-pack="$G receive-pack" ../sink main topic --tags &&
git -C source push -q --receive-pack="$G receive-pack" ../sink :topic &&
git -C sink show-ref && git -C sink fsck'
for mode in symref refs heads exit-code external; do
    case $mode in
        symref) args='--symref source' ;;
        refs) args='--refs --tags source' ;;
        heads) args='--heads source "t*"' ;;
        exit-code) args='--exit-code source missing' ;;
        external) args='--upload-pack=git-upload-pack --tags source' ;;
    esac
    t "transport.ls-$mode" exact "$transport_setup"' && $G ls-remote '"$args"
done
for mode in local bare nocheckout branch file; do
    case $mode in
        local) args='source' ;;
        bare) args='--bare source' ;;
        nocheckout) args='--no-checkout source' ;;
        branch) args='-b topic source' ;;
        file) args='--upload-pack=git-upload-pack "file://$PWD/source"' ;;
    esac
    t "transport.clone-$mode" exact "$transport_setup"' &&
    $G clone -q '"$args"' copy &&
    git -C copy show-ref --head && git -C copy fsck &&
    git -C copy config --local -l &&
    if [ -f copy/file ]; then cat copy/file && git -C copy status --porcelain; fi &&
    rm -rf copy'
done
for mode in default explicit prune git; do
    case $mode in
        default) args='' ;;
        explicit) args='origin main:refs/heads/local' ;;
        prune) args='--prune origin' ;;
        git) args='--upload-pack=git-upload-pack origin main' ;;
    esac
    t "transport.fetch-$mode" exact "$transport_setup"' &&
    git clone -q source copy &&
    git -C source branch -D topic &&
    git -C source commit --allow-empty -qm second &&
    git -C source tag -am second v2 &&
    git -C source tag lightweight &&
    (cd copy && $G fetch -q '"$args"' && cat .git/FETCH_HEAD && git show-ref && git fsck) &&
    rm -rf copy'
done
for peer in default git; do
    args=''
    [[ $peer == git ]] && args='--receive-pack=git-receive-pack'
    t transport.push-$peer exact "$transport_setup"' &&
    git init -qb main --bare sink && cd source &&
    $G push '"$args"' --atomic ../sink main topic:other --tags &&
    git commit -qm next --allow-empty &&
    $G push '"$args"' ../sink main &&
    $G push '"$args"' --delete ../sink other &&
    git reset -q --hard HEAD~ &&
    $G push '"$args"' --force ../sink main &&
    git -C ../sink show-ref && git -C ../sink fsck'
done
t transport.push-reject exact "$transport_setup"' &&
git init -qb main --bare sink && cd source &&
git commit -qm second --allow-empty &&
git push -q ../sink main &&
git reset -q --hard HEAD~ &&
$G push ../sink main'
t transport.push-current exact "$transport_setup"' &&
git clone -q source copy && cd copy &&
git commit -qm change --allow-empty &&
$G push origin main 2>err; echo $?; grep "remote rejected" err &&
git -C ../source rev-parse HEAD && cd .. && rm -rf copy source'
t transport.push-default exact "$transport_setup"' &&
git init -qb main --bare sink && git init -qb main --bare other && cd source &&
git remote add public ../sink && git remote add origin ../other &&
$G push public && git -C ../sink show-ref &&
{ $G push origin 2>/dev/null; echo $?; } &&
{ $G -c push.default=nothing push public 2>/dev/null; echo $?; } &&
$G -c push.default=current push origin && git -C ../other show-ref &&
git branch side && git branch extra && git push -q public side &&
git commit -qm more --allow-empty && git checkout -q side && git commit -qm side --allow-empty &&
$G -c push.default=matching push public && git -C ../sink show-ref'
t transport.hide exact "$transport_setup"' &&
git -C source config transfer.hideRefs refs/tags &&
git -C source config uploadpack.hideRefs refs/heads/topic &&
$G ls-remote source'
t transport.receive-no-ff exact "$transport_setup"' &&
git init -qb main --bare sink &&
git -C sink config receive.denyNonFastForwards true &&
git -C source commit --allow-empty -qm second &&
git -C source push -q ../sink main &&
git -C source push -f --receive-pack="$G receive-pack" ../sink topic:main 2>err; echo $?; grep "remote rejected" err &&
git -C sink rev-parse main'
t transport.receive-incremental exact "$transport_setup"' &&
git init -qb main --bare sink &&
seq 20000 >source/file &&
git -C source commit -qam large &&
git -C source push -q --receive-pack="$G receive-pack" ../sink main &&
echo more >>source/file &&
git -C source commit -qam edit &&
git -C source push -q --receive-pack="$G receive-pack" ../sink main &&
git -C sink fsck --strict && git -C sink show main:file | tail -2'
t transport.clone-sha256 exact '
git init --object-format=sha256 -qb main src &&
git -C src commit --allow-empty -qm initial &&
$G clone -q "file://$PWD/src" copy &&
git -C copy show-ref && git -C copy fsck --strict && rm -rf copy'
t transport.clone-detached exact "$transport_setup"' &&
git -C source commit --allow-empty -qm second &&
git -C source checkout -q HEAD~ &&
GIT_TEST_DEFAULT_INITIAL_BRANCH_NAME=main $G clone -q --bare source copy &&
git -C copy show-ref --head && cat copy/HEAD'
# A valid pack containing only the commit lacks its tree. Corrupt the
# checksum separately to cover both pre-publication failure paths.
for fault in missing-tree checksum; do
    t "transport.reject-$fault" exact "$transport_setup"' &&
    git init -qb main --bare sink &&
    id=$(git -C source rev-parse HEAD) &&
    printf "%040d %s refs/heads/main\0report-status\n" 0 "$id" >line &&
    printf "%04x" "$((4+$(wc -c <line)))" >request &&
    cat line >>request && printf 0000 >>request &&
    echo "$id" | git -C source pack-objects --stdout >data &&
    if test '"$fault"' = checksum; then
        head -c -20 data >>request && head -c 20 /dev/zero >>request
    else
        cat data >>request
    fi &&
    $G receive-pack --stateless-rpc sink <request >report 2>err &&
    grep -aq "ng refs/heads/main" report &&
    test -z "$(find sink/refs sink/objects -type f)" && echo rejected'
done
# A linked worktree's `.git` is a `gitdir:` file; upload-pack must follow it (git's enter_repo does).
t transport.from-linked-worktree exact "$transport_setup"' &&
git -C source worktree add -q ../linked topic &&
$G ls-remote linked && git clone -q --upload-pack="$G upload-pack" "file://$PWD/linked" copy &&
git -C copy show-ref && git -C copy fsck && rm -rf copy'
# A checkout after clone leaves no ORIG_HEAD and only the clone entry in the reflog.
t transport.clone-checkout-state exact "$transport_setup"' && $G clone -q source copy && cat copy/file && git -C copy status --porcelain &&
test ! -e copy/.git/ORIG_HEAD && git -C copy reflog --format=%gs && rm -rf copy'
