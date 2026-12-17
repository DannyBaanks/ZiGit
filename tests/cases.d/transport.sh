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
for args in '--symref' '--refs --tags' '--heads "t*"' '--exit-code source missing' '--upload-pack=git-upload-pack --tags'; do
    [[ $args == *source* ]] || args="$args source"
    [[ $args != *'"t*"'* ]] || args='--heads source "t*"'
    t "transport.ls-${args%% *}" exact "$transport_setup"' && $G ls-remote '"$args"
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
