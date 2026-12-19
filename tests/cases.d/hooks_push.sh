# send-pack is plumbing. Even a rejecting hook must only run for push.
t hooks.send-pack-stdin exact '
git init -q && git commit -qm first --allow-empty && git init -q --bare sink &&
printf "#!/bin/sh\necho \"\$@\" >ran\ncat >>ran\nexit 23\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push &&
printf "master:refs/heads/master\n" | $G send-pack --stdin sink
echo "send-pack=$?"
test ! -e ran || cat ran
git -C sink show-ref &&
git commit -qm second --allow-empty &&
git remote add upstream sink &&
$G push upstream master:refs/heads/master
echo "push=$?"
cat ran && git -C sink show-ref && git -C sink fsck --strict
'

t hooks.pre-push-batch exact '
git init -q && git commit -qm first --allow-empty && git init -q --bare sink &&
git push -q sink master master:refs/heads/old &&
git commit -qm second --allow-empty &&
printf "#!/bin/sh\necho \"\$@\"\ncat\nexit 7\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push &&
$G push sink HEAD:refs/heads/z :refs/heads/old master master:refs/heads/a
echo "push=$?"
git -C sink show-ref
'

t hooks.pre-push-no-verify exact '
git init -q && git commit -qm first --allow-empty && git init -q --bare sink &&
printf "#!/bin/sh\necho \"\$@\"\ncat\nexit 19\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push &&
$G push -q --no-verify sink master && git -C sink show-ref &&
$G push sink master
'

t hooks.pre-push-accept exact '
git init -q && git commit -qm first --allow-empty && git init -q --bare sink &&
printf "#!/bin/sh\necho \"\$@\" >ran\ncat >>ran\n" >.git/hooks/pre-push &&
chmod +x .git/hooks/pre-push &&
$G push -q sink master &&
cat ran && git -C sink show-ref && git -C sink fsck --strict
'
