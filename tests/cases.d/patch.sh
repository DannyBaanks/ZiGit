# Git produces all input patches. Also inspect worktree bytes and the decoded index.
patch_base='
git init -q &&
seq 12 >f && echo old >g && git add f g && git commit -qm base &&
sed -i "s/^6$/changed/" f && git diff >p && git restore f
'
t patch.check exact "$patch_base"'
$G apply --index --check p && git diff --exit-code && git diff --cached --exit-code &&
$G apply --index p && git ls-files -s && cat f && $G apply -R --index <p && git diff --exit-code HEAD'
t patch.cached exact "$patch_base"'
echo local >f; $G apply --cached p && cat f && git show :f'
t patch.dirty exact "$patch_base"'
echo local >>f; $G apply --index p; echo $?; cat f; git ls-files -s'
t patch.atomic exact "$patch_base"'
echo next >g; git diff g >>p; echo wrong >g; $G apply p; echo $?; cat f g; git ls-files -s'
t patch.invalid exact "$patch_base"'
sed "s,b/f,b/../evil," p | $G apply'
t patch.corrupt exact "$patch_base"'
sed "s/-3,7/-3,70/" p | $G apply'
t patch.empty exact 'git init -q; echo message | $G apply'
t patch.missing exact "$patch_base"'rm f; $G apply p'
t patch.mode exact "$patch_base"'
git mv f "new name"; chmod +x "new name"; git rm -q g; mkdir d; printf last >d/a; ln -s a d/link
git add d "new name"; git diff --cached -M >p; git reset -q --hard
$G apply --index p && git ls-files -s && readlink d/link && cat d/a && $G apply -R --index p && git diff HEAD'
t patch.copy exact "$patch_base"'
cp f clone; git add clone; git diff --cached -C --find-copies-harder >p; git reset -q --hard
$G apply --index p && cat f clone && git ls-files -s'
t patch.stat exact "$patch_base"'
git mv f renamed; git rm -q g; printf "\0bin" >binary; git add binary; git diff --cached --binary >p
$G apply --stat --numstat --summary p; $G apply -R -z --numstat p; git ls-files -s'
t patch.binary exact "$patch_base"'
printf "\0" >bin; seq 500 >>bin; git add bin; printf "two" >>bin; printf "\0new" >literal; git add -N literal
git diff --binary >p; grep -aE "^(delta|literal)" p; git restore bin; git rm -q --cached literal; rm literal
$G apply --index p && git ls-files -s && git hash-object bin literal && $G apply -R --index p && git ls-files -s'
t patch.binary-invalid exact "$patch_base"'
printf "\0bad" >f; git diff --binary >p; echo wrong >f; $G apply p; echo $?; cat f'
t patch.path exact "$patch_base"'
echo next >g; git diff g >>p; mkdir dir; cp f g dir
$G apply --directory=dir --exclude=dir/g --include="dir/*" p && cat dir/* && cat f g'
t patch.traditional exact 'printf "old\n" >f; printf "%s\n" "--- f" "+++ f" "@@ -1 +1 @@" "-old" "+new" | $G apply -p0 && cat f'
t patch.zero exact "$patch_base"'
sed -i "s/^5$/five/;s/^11$/eleven/" f; git diff -U0 >p; git restore f
$G apply --unidiff-zero p && cat f'
t patch.fuzz exact "$patch_base"'sed "s/^ 3/ z/" p | $G apply -C2 && cat f'
t patch.offset exact "$patch_base"'sed -i "1i prefix" f; $G apply --verbose p && cat f'
t patch.reject exact "$patch_base"'echo bad >f; $G apply --reject p; echo $?; cat f f.rej'
t patch.space exact "$patch_base"'
sed "s/^ 3/ 3 /" p | $G apply --ignore-whitespace; echo $?; cat f'
for policy in fix warn nowarn error; do
    t "patch.ws-$policy" exact "$patch_base"'
    sed "s/changed/changed  /" p | $G apply --whitespace='"$policy"'; echo $?; cat -A f'
done
t patch.three exact "$patch_base"'
sed -i "s/^1$/other/" f; git add f; $G apply --3way p && cat f && git ls-files -s'
t patch.conflict exact "$patch_base"'
sed -i "s/^6$/other/" f; git add f; $G apply --3way p; echo $?; cat f; git ls-files -u'
t patch.cached-conflict exact "$patch_base"'
sed -i "s/^6$/other/" f; git add f; $G apply --3way --cached p; echo $?; cat f; git ls-files -u'
t patch.symlink exact "$patch_base"'
mkdir dest; ln -s dest link; cp f dest; $G apply --directory=link p; echo $?; cat dest/f'
t patch.ws-attr exact "$patch_base"'
echo "f -whitespace" >.gitattributes; sed "s/changed/changed  /" p | $G apply --whitespace=error && cat -A f'
t patch.ws-indent exact "$patch_base"'
sed "s/changed/\tchanged/" p | $G -c core.whitespace=tab-in-indent,tabwidth=4 apply --whitespace=fix && cat -A f'
t patch.three-add exact "$patch_base"'
echo abc >new; git add new; git diff --cached >p; echo different >new; git add new
$G apply -3 p; echo $?; cat new; git ls-files -s'
t patch.symlink-new exact "$patch_base"'
ln -s .git link; git add link; git diff --cached >p; git reset -q --hard
mkdir link; echo evil >link/evil; git add link; git diff --cached >>p; git reset -q --hard
$G apply --cached p; echo $?; git ls-files -s'

patch_series="$patch_base"'
echo one >>f; git commit -qam "topic: first change" -m "Detail."
echo new >added; git add added; git commit -qm "add file"
'
t patch.format-range exact "$patch_series"'$G format-patch --stdout HEAD~2..HEAD'
t patch.format-since exact "$patch_series"'$G format-patch --stdout --no-numbered --no-signature HEAD~2'
t patch.format-one exact "$patch_series"'$G format-patch --stdout -1 --signoff --numbered --subject-prefix=RFC --zero-commit'
t patch.format-cover exact "$patch_series"'$G format-patch -2 --stdout --cover-letter --signoff --base=HEAD~2'
t patch.format-base exact "$patch_series"'$G format-patch -2 --stdout --base=HEAD~2'
t patch.format-files exact "$patch_series"'$G format-patch -o out -2 && cat out/*'
t patch.format-root exact "$patch_series"'$G format-patch --stdout --root --numbered'
t patch.format-utf8 exact "$patch_series"'echo more >>f; git commit -qam "test: Un café?"; $G format-patch -1 --stdout'
t patch.format-header exact "$patch_series"'$G format-patch --stdout --to=a@example.com --cc=b@example.com --from --signature=local -1'
t patch.format-prereq exact "$patch_series"'$G format-patch -1 --stdout --base=HEAD~2'
for policy in stable unstable verbatim; do
    t "patch.id-$policy" exact "$patch_series"'git diff HEAD~2 HEAD | $G patch-id --'"$policy"'
    git format-patch --stdout -2 | $G patch-id --'"$policy"
done
t patch.id-binary exact "$patch_base"'printf "\0changed" >f; git diff --binary | $G patch-id --stable'
t patch.format-empty exact "$patch_base"'git commit --allow-empty -qm empty; $G format-patch --stdout -1'
t patch.format-upstream exact "$patch_series"'git branch side; git checkout -q HEAD~2; echo one >>f; git commit -qam equivalent; $G format-patch --stdout --ignore-if-in-upstream HEAD..side'
t patch.mailsplit exact "$patch_series"'
mkdir out; git format-patch -2 --stdout >box; $G mailsplit -oout -d3 -f7 box && ls out && cat out/*'
t patch.mboxrd exact 'mkdir out; printf "From nobody Mon Sep 17 00:00:00 2001\r\nSubject: hi\r\n\r\n>>From you\r\n" | $G mailsplit -oout --mboxrd && cat -A out/*'
t patch.mailsplit-invalid exact 'mkdir out; echo invalid | $G mailsplit -oout'
t patch.mailinfo exact "$patch_series"'
git format-patch -1 HEAD~ --stdout | $G mailinfo msg diff && cat -A msg diff'
t patch.mailinfo-mime exact "$patch_series"'
echo more >>f; git commit -qam "test: Un café?" -m "body"; git format-patch -1 --stdout | $G mailinfo -u msg diff && cat msg diff'
t patch.mailinfo-header exact 'printf "From: Doe <a@b>\nSubject: Re: [PATCH] [other] topic\nMessage-Id: <id>\n\nbody\n\n---\nfoo\n" | $G mailinfo -b --message-id msg diff && cat -A msg diff'
t patch.mailinfo-keep exact "$patch_series"'
git format-patch -1 --stdout | $G mailinfo -k msg diff && cat msg diff'
t patch.strip exact 'printf "\n  hi  \n\n\nthere\t" | $G stripspace'
t patch.strip-comments exact 'git init -q; printf "old\n; ignore\n\nnew\n" | $G -c core.commentchar=";" stripspace -s'
t patch.strip-comment-lines exact 'printf "one  \n\n\ttwo" | $G stripspace -c'

patch_am="$patch_series"'
git format-patch -2 --stdout >box; git reset -q --hard HEAD~2
'
patch_stop="$patch_am"'
echo local >>f; git commit -qam conflict
'
t patch.am exact "$patch_am"'
$G am box && git log -2 --format=raw && git ls-files -s && cat f added && git rev-parse ORIG_HEAD && git reflog -2 --format=%gs'
t patch.am-stdin exact "$patch_am"'$G am -s --keep <box && git log -2 --format=raw'
t patch.am-stop exact "$patch_stop"'
$G am box; echo $?; git ls-files -s; cat .git/rebase-apply/{next,last,abort-safety,author-script,info,msg,final-commit,patch}'
t patch.am-quit exact "$patch_stop"'
$G am box; echo $?; $G am --quit && cat f && git log -1 --format=%H'
t patch.am-skip exact "$patch_stop"'
$G am box; echo $?; $G am --skip && cat f added && git log -1 --format=raw'
t patch.am-continue exact "$patch_stop"'
$G am box; echo $?; echo fixed >f; git add f; $G am --continue && git log -2 --format=raw && cat f added'
t patch.am-abort exact "$patch_am"'
echo untracked >added; $G am box; echo $?; $G am --abort && cat f added && git log -1 --format=%H && git ls-files -s'
t patch.am-conflict exact "$patch_stop"'
$G am -3 box; echo $?; cat f; git ls-files -u; $G am --abort && cat f && git ls-files -s'
t patch.am-resume-git exact "$patch_stop"'
git am box; echo $?; echo fixed >f; git add f; $G am --continue && git log -2 --format=raw'
t patch.am-no-state exact 'git init -q; $G am --abort'
t patch.am-dirty exact "$patch_am"'
echo dirty >f; git add f; $G am box; echo $?; $G am --abort && cat f && git ls-files -s'
t patch.am-empty exact "$patch_base"'git commit --allow-empty -qm empty; git format-patch --stdout -1 >box; git reset -q --hard HEAD~; $G am box; echo $?; $G am --allow-empty && git show -s --format=raw'
t patch.am-three-clean exact "$patch_am"'
sed -i "s/^11$/eleven/" f; git commit -qam local; $G am -3 box && cat f && git log -2 --format=raw'

patch_msg='printf "subject\n\nbody\n\nTest: one\n more\nSigned-off-by: Example <a@b>\n\n---\npatch\n" >msg'
t patch.trailer-parse exact "$patch_msg;"'$G interpret-trailers --parse msg'
t patch.trailer-replace exact "$patch_msg;"'$G interpret-trailers --if-exists=replace --trailer Test=two msg'
t patch.trailer-add exact "$patch_msg;"'$G interpret-trailers --where=start --trailer "Acked-by: Alice" --trailer "Test=ab" <msg'
t patch.trailer-in-place exact "$patch_msg;"'$G interpret-trailers --in-place --trailer "Key: value" msg && cat msg'
t patch.trailer-trim exact 'echo title | $G interpret-trailers --trim-empty --trailer empty --trailer ok=yes'
t patch.trailer-cfg exact 'git init -q; echo title | $G -c "trailer.sign.key=Signed-off-by: " interpret-trailers --trailer sign=test'
t patch.trailer-duplicate exact 'printf "subject\n\nTest: value\n" | $G interpret-trailers --trailer test=value'

t patch.recount-context exact 'git init -q; echo other >a; printf "%s\n" "--- a/a" "+++ b/a" "@@ -1 +1 @@" " hello" | $G apply -C0 --recount; echo $?; cat a'
t patch.index-atomic exact "$patch_base"'
echo next >g; git diff g >>p; git restore g; sed -i "s/^-old/-bad/" p
$G apply --index p; echo $?; cat f g; git ls-files -s'
t patch.reject-partial exact "$patch_base"'
sed -i "s/^1$/first/;s/^12$/last/" f; git diff >p; git restore f; sed -i "s/^12$/other/" f
$G apply --reject p; echo $?; cat f f.rej'
t patch.strip-two exact "$patch_base"'
sed "s|a/f|old/a/f|g;s|b/f|new/b/f|g" p | $G apply -p2 && cat f'
t patch.sha256-binary exact 'git init -q --object-format=sha256; printf "\0old" >bin; git add bin; printf "\0new" >bin
git diff --binary >p; git restore bin; $G apply --index p && git ls-files -s && $G apply --index -R p && git ls-files -s'
t patch.cached-parent exact "$patch_base"'
mkdir d; echo new >d/file; git add -N d/file; git diff d >p; git rm --cached -q d/file; mv d dir; echo old >d; git add d
$G apply --cached p; echo $?; git ls-files -s; git write-tree'
t patch.cached-child exact "$patch_base"'
echo new >d; git add -N d; git diff d >p; git rm --cached -q d; mv d other; mkdir d; echo old >d/file; git add d
$G apply --cached p; echo $?; git ls-files -s; git write-tree'
