t f3.init.config exact 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.defaultBranch GIT_CONFIG_VALUE_0=trunk $G init r && $G init -qbmain s'
t f3.init.hint exact 'GIT_CONFIG_GLOBAL=/dev/null $G init r && GIT_CONFIG_GLOBAL=/dev/null $G init -q s'
t f3.init.gitdir exact 'GIT_DIR=repo.git $G init -b topic && GIT_DIR=repo.git $G init'
t f3.init.env-work exact 'GIT_WORK_TREE=. GIT_DIR=meta $G init && cat meta/config'
t f3.init.bare exact 'GIT_DIR=x.git $G init --bare && $G init --bare -qbdev nested.git'
t f3.init.separate exact '$G init --separate-git-dir=meta.git r && cat r/.git && $G init r && git -C r rev-parse --absolute-git-dir'
t f3.init.move exact 'git init -q r && git -C r commit --allow-empty -qm first && $G init --separate-git-dir meta.git r && $G init --separate-git-dir=new.git r && git -C r log --oneline'
t f3.init.incompatible exact '$G init --bare --separate-git-dir=repo.git'
t f3.init.reinit exact 'git init -q r && $G init -q -b ignored r && $G init --initial-branch=trunk r'
t f3.init.bad exact '$G init -b bad..branch r'

# A diamond with a shared base and skewed clocks. Real Git constructs
# the fixture independently of both commit and the walker under test.
f3_history='
git init -q &&
tree=$(git write-tree) &&
root=$(git commit-tree "$tree" -m root) &&
left=$(GIT_COMMITTER_DATE="1112914010 +0430" git commit-tree "$tree" -p "$root" -m left) &&
right=$(GIT_COMMITTER_DATE="1112913010 +0530" git commit-tree "$tree" -p "$root" -m right) &&
side=$(GIT_COMMITTER_DATE="1112912510 +0530" git commit-tree "$tree" -p "$right" -m side) &&
tip=$(git commit-tree "$tree" -p "$left" -p "$side" -m "two
lines" -m "body" -m "end") &&
git update-ref HEAD "$tip" &&
git branch topic "$side" && git tag -a release -m tag && git tag other &&
'
for style in medium full short fuller raw oneline; do
    t f3.log.$style exact "$f3_history"'$G log --pretty='"$style"
done
for style in default iso iso-strict rfc short raw unix; do
    t f3.log.date-$style exact "$f3_history"'$G log --format="%ad %cd" --date='"$style"
done
t f3.log.default exact "$f3_history"'$G log'
t f3.log.fields exact "$f3_history"'$G log --format="%H %h %T %t %P %p%n%an %ae %ad %cn %ce %cd%n%s%n%b:%B%%%x00%d"'
t f3.log.relative exact "$f3_history"'$G log --format="%ar %cr %aI %cD %at %cs"'
t f3.log.format exact "$f3_history"'$G log --pretty=format:%h:%s --abbrev=12 && $G log --pretty=tformat:%h'
t f3.log.oneline-short exact "$f3_history"'$G log --oneline --decorate'
t f3.log.decorated exact "$f3_history"'git pack-refs --all && $G log --decorate=short --abbrev-commit'
t f3.log.topo exact "$f3_history"'$G log --topo-order --oneline'
t f3.log.date-order exact "$f3_history"'$G log --date-order --oneline'
t f3.log.reverse exact "$f3_history"'$G log --reverse --skip=1 --max-count=3 --oneline'
t f3.log.ranges exact "$f3_history"'$G log topic.. --oneline && $G log HEAD ^HEAD^ --format=%s && $G log HEAD~2..topic -n 2'
t f3.log.filters exact "$f3_history"'$G log --first-parent -2 && $G log --no-merges -n2 && $G log --merges --pretty=fuller'
t f3.log.all exact "$f3_history"'git checkout -q --detach HEAD^ && git commit -qm extra --allow-empty && $G log --all --decorate --oneline'
t f3.log.ties exact 'git init -q && git commit -qm root --allow-empty && git checkout -qb side && git commit -qm second --allow-empty && git checkout -q master && git commit -qm first --allow-empty && git merge -qm merge side && $G log --oneline && $G log --format=%s --topo-order && $G log --format=%s --date-order'
t f3.log.sha256 exact 'git init -q --object-format=sha256 && git commit -qm "" --allow-empty --allow-empty-message && $G log && $G log --oneline && $G log --format="%T %h %p %s"'
t f3.log.unborn exact 'git init -qbmain && $G log'
t f3.log.unknown exact 'git init -q && $G log missing'
t f3.log.bad-format exact 'git init -q && $G log --pretty=bogus'
t f3.rev-list.walk exact "$f3_history"'$G rev-list --reverse --max-count=3 HEAD && $G rev-list --count --all && $G rev-list --topo-order --all'
t f3.rev-list.range exact "$f3_history"'$G rev-list --count HEAD^..HEAD && $G rev-list HEAD ^topic && $G rev-list --format="%h %p" HEAD'
