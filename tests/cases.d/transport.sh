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
