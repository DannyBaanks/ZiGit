history_setup='
git init -q
echo base >file && git add file && git commit -qm base
git branch side
echo left >>file && git commit -qam "Left subject"
git checkout -q side
echo right >other && git add other && git commit -qm Right
git checkout -q master
git merge -q --no-ff -m combine side
git tag v1 HEAD~2
'
t history.parents exact "$history_setup"'
$G rev-parse HEAD^@ HEAD^! HEAD^-2 --not side ^v1
$G rev-parse --symbolic HEAD^@ HEAD^! HEAD^-
$G rev-list --parents HEAD^-2
'
t history.range exact "$history_setup"'
$G rev-parse HEAD^1...side v1..HEAD :/Left
$G rev-list --boundary --left-right HEAD^1...side
$G rev-list --left-right --count HEAD^1...side
'
t history.glob exact "$history_setup"'
$G rev-parse --branches --tags=v* --glob=heads/s*
$G rev-list --branches --not --tags
'
t history.filters exact "$history_setup"'
$G log --format=%s --author=Thor --committer=Mitter -i -E --grep="left|right"
$G log --format=%s --grep=Left --grep=subject --all-match -F
$G log --format=%s --invert-grep --grep=base --min-parents=1 --max-parents=1 --since=@1112912053 --until=@1112912054
$G rev-list --children --author-date-order HEAD
'
t history.paths exact "$history_setup"'
$G log --oneline -- file
$G log --format=%s -- other
$G rev-list --ancestry-path side..HEAD
'
t history.tags exact "$history_setup"'
$G tag v10 HEAD^
$G tag -a v2 -m "my release" -m body
git cat-file tag v2
$G tag -n3 --sort=version:refname
$G tag --points-at HEAD
$G tag --contains side
$G tag --contains v1 --no-contains side
$G tag -l "v?"
$G tag -f v10 side
git pack-refs --all
$G tag -d v10 v2
git show-ref --tags
'
t history.tag-file exact "$history_setup"'
printf "test  \n\n#ignored\n\nmore\n" >msg
$G tag -F msg release
git cat-file tag release
$G tag --sort=creatordate
$G tag release
'
t history.show exact "$history_setup"'
$G show HEAD^
$G show --stat --format=%s HEAD^
$G show --name-only --oneline v1
$G show HEAD:file
$G show HEAD^{tree}
git tag -a release -m "new release" HEAD^
$G show -s release
'
t history.diff exact "$history_setup"'
$G log --oneline --name-status
$G log --stat HEAD^
$G log -p --format=%s -- file
'
t history.pretty exact "$history_setup"'
$G log --format=reference
$G log -1 --format=email HEAD^
git notes add -m remark
$G log -z --format="%C(red)%h%C(reset)%n%N"
$G log --oneline -z
'
t history.describe exact "$history_setup"'
$G describe --tags HEAD
git tag -am annotated v2 HEAD^
$G describe --long --abbrev=9
$G describe --all
$G describe --tags --match "v*" --exclude v2
$G describe --exact-match HEAD^
$G describe --always --match nope
echo changed >>file
$G describe --dirty
'
t history.names exact "$history_setup"'
$G name-rev --tags v1
$G name-rev --name-only HEAD
git rev-parse v1 | $G name-rev --tags --annotate-stdin
$G describe --contains v1
'
t history.shortlog exact "$history_setup"'
$G shortlog -sne HEAD
$G shortlog -nsc HEAD
git log --format=full | $G shortlog -nsc
$G shortlog HEAD
git log HEAD | $G shortlog -se
git log --pretty=raw | $G shortlog -n
'
t history.select exact "$history_setup"'
GIT_COMMITTER_DATE="1112920000 +0000" git commit -q --allow-empty -m newest --date="1112920000 +0000" --author="New <n@example.com>"
$G show -s --format=%s HEAD~2 HEAD
$G log --format=%s --grep Left
$G rev-parse --exclude=si* --branches --tags
$G rev-list --ancestry-path=side v1..HEAD
$G tag -n v1
$G tag --no-contains HEAD
git tag -m hi release HEAD
$G name-rev --tags --name-only release
'
t history.fields exact "$history_setup"'
git config transfer.hideRefs refs/tags/
$G rev-parse --exclude-hidden=fetch --all
$G rev-parse --verify ^HEAD
$G log --format="%<(10,trunc)%s|%>(8,ltrunc)%an|%><(7)%s%n%-b%+b" HEAD^
'
t history.lock exact "$history_setup"'
touch .git/refs/tags/test.lock
$G tag test 2>/dev/null
echo $?
test -f .git/refs/tags/test.lock && test ! -e .git/refs/tags/test
mv .git/refs/tags/test.lock saved-lock && $G tag test && git rev-parse test
'
