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
