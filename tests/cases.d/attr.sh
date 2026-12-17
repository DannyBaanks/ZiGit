t attr.states exact '
git init -q && mkdir d &&
printf "* a b -c val=red\nd/** !a -b\nd/ directory\n" >.gitattributes &&
echo "x b val=blue" >d/.gitattributes &&
echo "d/x val=info" >.git/info/attributes &&
$G check-attr a b c val directory -- x d/ d/x d/y &&
(cd d && $G check-attr --all -- ./x ../x)
'
t attr.macros exact '
git init -q &&
printf "[attr]bundle binary extra=on\n[attr]cycle cycle test\n* bundle cycle\nx -bundle\ny text !extra\n" >.gitattributes &&
$G check-attr -a f x y
'
t attr.stdin exact '
git init -q &&
printf "\"a b\" special\n**/x[0-9] match\n" >.gitattributes &&
printf "\"a b\"\nd/x1\n\"a\\\\tb\"\n" | $G check-attr --stdin special match &&
printf "x1\0a b\0line\nbreak\0" | $G check-attr -z --stdin match special
'
t attr.sources exact '
git init -q && echo "* a=old" >.gitattributes &&
git add .gitattributes && git commit -qm base &&
echo "* a=staged" >.gitattributes && git add .gitattributes &&
echo "* a=work" >.gitattributes &&
$G check-attr --source=HEAD a f && $G check-attr --cached a f &&
$G check-attr a f && rm .gitattributes && $G check-attr a f
'
t attr.xdg exact '
git init -q && export XDG_CONFIG_HOME="$PWD/xdg" &&
mkdir -p xdg/git && echo "* global" >xdg/git/attributes &&
$G check-attr -a f &&
echo "* other" >custom && git config core.attributesfile custom && $G check-attr -a f
'
t attr.invalid exact '
git init -q && mkdir d &&
printf "!neg ignored\n* bad/name\n" >.gitattributes &&
echo "[attr]local fail" >d/.gitattributes &&
$G check-attr --all d/f && $G check-attr bad/name -- f
'
t attr.bad-source exact '
git init -q && $G check-attr --source=no-such-tag a f
'
t attr.hash-paths exact '
git init -q && printf "*.txt text\nraw -text\n" >.gitattributes &&
printf "a\r\nb\n" >raw && cp raw "a b.txt" &&
$G hash-object --path=out.txt -w --stdin <raw &&
$G hash-object --path raw "a b.txt" && $G hash-object --no-filters "a b.txt" &&
printf "\"a b.txt\"\nraw" | $G hash-object --stdin-paths -w &&
mkdir d && (cd d && $G hash-object --path=../out.txt ../raw)
'
t attr.eol exact '
git init -q && printf "a text eol=lf\nb eol=crlf\nc -text\nd binary\n" >.gitattributes &&
for f in a b c d; do printf "a\r\nb\n" >"$f"; done &&
$G add a b c d && git ls-files --stage &&
rm a b c d && $G checkout -- a b c d && git ls-files --eol && cat a b c d
'
t attr.autocrlf exact '
git init -q && git config core.autocrlf true &&
printf "one\ntwo\r\n" >mixed && printf "a\0\r\n" >nul && printf "a\rb\r\n" >cr &&
printf "\001a\r\n" >ctrl && printf "\t\033\r\n" >text &&
$G add . && git ls-files --stage && rm mixed nul cr ctrl text &&
$G checkout-index -a && cat mixed nul cr ctrl text
'
t attr.safe exact '
git init -q && git config core.autocrlf input && git config core.safecrlf true &&
printf "bad\r\n" >f && $G hash-object f &&
{ $G add f; echo $?; } && test ! -e .git/index.lock &&
git config core.safecrlf warn && $G add f && git show :f
'
t attr.safe-lf exact '
git init -q && git config core.autocrlf true && git config core.safecrlf true &&
echo one >f && $G hash-object -w f
'
t attr.renormalize exact '
git init -q && printf "a\r\n" >a && git add a &&
echo "* text=auto" >.gitattributes && printf "b\r\n" >a && cp a untracked &&
$G add a && git show :a && $G add --renormalize . && git show :a && git ls-files
'
t attr.ident exact '
git init -q && echo "f ident text eol=crlf" >.gitattributes &&
printf "\$Id: old \$\r\n\$Id\$\r\n\$Id: broken\r\n" >f &&
$G add f && git show :f && rm f && $G restore f && cat f &&
touch -t 200001010000 f && $G status --short && $G diff
'
t attr.ident256 exact '
git init -q --object-format=sha256 && echo "f ident" >.gitattributes &&
echo "\$Id\$" >f && git add f && rm f && $G checkout -- f && cat f
'
t attr.commit-all exact '
git init -q && echo "f text" >.gitattributes && echo old >f &&
git add . && git commit -qm base && printf "changed\r\n" >f &&
$G commit -a -q -m changed && git show HEAD:f && git ls-files --stage
'
t attr.switch exact '
git init -q && echo "d/f text eol=crlf" >.gitattributes && mkdir d &&
printf "one\r\n" >d/f && git add . && git commit -qm one &&
git checkout -qb topic && echo "d/f -text" >.gitattributes &&
echo two >d/f && git add . && git commit -qm two &&
$G switch -q master && cat d/f && printf "three" >d/f &&
$G reset --hard -q && cat d/f
'
t attr.config-eol exact '
git init -q && git config core.eol crlf && echo "* text" >.gitattributes &&
printf "a\r\n" >f && git add f && rm f && $G checkout-index f && cat f &&
git config core.autocrlf input && rm f && $G checkout-index f && cat f
'
t attr.diff-clean exact '
git init -q && echo "* text" >.gitattributes && git config core.safecrlf false &&
echo base >f && git add f && printf "new\r\n" >f && $G diff
'
t attr.status exact '
git init -q && echo "* text" >.gitattributes &&
printf "same\r\n" >f && git add . 2>/dev/null && git commit -qm base &&
touch -t 200001010000 f && $G status --porcelain
'
t attr.diff-warning exact '
git init -q && git config core.safecrlf true && git config core.autocrlf input &&
echo old >f && git add f && printf "new\r\n" >f && $G diff
'
t attr.deleted-rules exact '
git init -q && git config core.autocrlf true && echo "f -text" >.gitattributes &&
git add .gitattributes 2>/dev/null && git commit -qm before &&
git rm -q .gitattributes && printf "one\r\n" >f && git add f && git commit -qm after &&
git checkout -q HEAD^ && $G checkout -q master && cat f
'
t attr.filters exact '
git init -q && git config filter.rot.clean "tr a-z A-Z" &&
git config filter.rot.smudge "tr A-Z a-z" && git config filter.rot.required true &&
echo "*.rot filter=rot text eol=crlf" >.gitattributes &&
mkdir sub && printf "abc\r\n" >sub/f.rot && (cd sub && $G add f.rot) &&
git show :sub/f.rot && rm sub/f.rot && $G checkout -- sub/f.rot && cat sub/f.rot &&
printf "def\r\n" >sub/f.rot && $G diff
'
t attr.filter-path exact '
git init -q && git config filter.args.clean "echo %f; cat" &&
echo "* filter=args" >.gitattributes && name="a !b \$var $(printf "\047") ;" &&
echo payload >"$name" && $G hash-object "$name" && $G add "$name" && git show ":$name"
'
t attr.required exact '
git init -q && git config filter.fail.clean false && git config filter.fail.required true &&
echo "* filter=fail" >.gitattributes && echo data >f &&
{ $G add f; echo $?; } && test ! -e .git/index.lock && git ls-files --stage
'
t attr.smudge-fail exact '
git init -q && echo data >f && git add f && rm f &&
echo "* filter=fail" >.gitattributes && git config filter.fail.clean cat && git config filter.fail.required true &&
{ $G checkout -- f; echo $?; } && test ! -e .git/index.lock && test ! -e f
'
t attr.optional exact '
git init -q && git config filter.opt.clean "echo %f; exit 2" &&
echo "* filter=opt" >.gitattributes && echo data >f && $G add f && git show :f
'
t attr.empty-filter exact '
git init -q && git config filter.head.clean "echo header; cat" &&
git config filter.head.smudge "sed 1d" && echo "* filter=head" >.gitattributes &&
>empty && $G add empty && git show :empty && rm empty && $G checkout-index empty && cat empty
'
t attr.diff-binary exact '
git init -q && printf "a -diff\nb binary\nc diff\n" >.gitattributes &&
echo plain >a && cp a b && printf "data\0one\n" >c &&
git add a b c && echo changed >a && cp a b && printf "data\0two\n" >c &&
$G diff && $G diff --numstat && $G diff --text -- a b &&
git add a b c && $G diff --cached --stat
'
t attr.textconv exact '
git init -q && git config diff.upper.textconv "tr a-z A-Z <" &&
echo "f diff=upper" >.gitattributes && echo one >f && git add f &&
echo two >f && $G diff && $G diff --no-textconv &&
git add f && $G diff --cached --textconv
'
t attr.driver-binary exact '
git init -q && git config diff.data.binary true &&
echo "f diff=data" >.gitattributes && echo one >f && git add f &&
echo two >f && $G diff --stat -p
'
attr_merge_fixture() {
    git init -q && echo "f merge=$1" >.gitattributes &&
    echo original >f && git add . && git commit -qm root &&
    git checkout -qb side && echo theirs >f && git commit -qam side &&
    git checkout -q master && echo ours >f && git commit -qam ours
}
t attr.union exact '
attr_merge_fixture union && $G merge --no-edit side && cat f && git ls-files -s
'
t attr.merge-binary exact '
attr_merge_fixture binary && { $G merge side; echo $?; } && cat f && git ls-files -u
'
t attr.linked exact '
git init -q main && cd main && echo init >f && git add f && git commit -qm one &&
git worktree add -q --detach ../other && echo "* x=shared" >.git/info/attributes &&
git config core.autocrlf input && cd ../other && $G check-attr -a f &&
printf "work\r\n" >f && $G add f && git show :f
'
