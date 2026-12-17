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
