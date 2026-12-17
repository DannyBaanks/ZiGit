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
