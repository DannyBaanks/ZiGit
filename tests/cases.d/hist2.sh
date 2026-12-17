# F11 history. Git creates the fixtures, including the uncommitted edits.
hist2_fixture='
git init -q &&
printf "first()\n  alpha\n  beta\n\nsecond()\n  gamma\n" >f &&
git add f && git commit -qm initial &&
sed -i "2s/alpha/alpha new/;6s/gamma/gamma new/" f &&
GIT_AUTHOR_NAME=B git commit -qam edited'
for hist2_option in default long terse classic porcelain lines incremental reverse root ranges function regex config ignore whitespace; do
    case $hist2_option in
        default) hist2_cmd="blame f" ;;
        long) hist2_cmd="blame -lenft HEAD -- f" ;;
        terse) hist2_cmd="blame -s -L1,2 -L4,+2 f" ;;
        classic) hist2_cmd="annotate f HEAD~" ;;
        porcelain) hist2_cmd="blame -p f" ;;
        lines) hist2_cmd="blame --line-porcelain f" ;;
        incremental) hist2_cmd="blame --incremental f" ;;
        reverse) hist2_cmd="blame --reverse HEAD~..HEAD f" ;;
        root) hist2_cmd="blame -c --root --abbrev=13 f" ;;
        ranges) hist2_cmd="blame -L 5,-2 -L1,2 -L3,4 f" ;;
        function) hist2_cmd="blame -L:first f" ;;
        regex) hist2_cmd="blame -L /alpha/,/second/ f" ;;
        config) hist2_cmd="-c blame.date=short -c blame.showEmail=true -c blame.blankBoundary=true blame f" ;;
        ignore) hist2_cmd="-c blame.markIgnoredLines=true blame --ignore-rev HEAD f" ;;
        whitespace) hist2_cmd="blame -w --abbrev=9 ^HEAD f" ;;
    esac
    t "hist2.blame.$hist2_option" exact "$hist2_fixture && \$G $hist2_cmd"
done
t hist2.blame.file exact "$hist2_fixture"' &&
git rev-parse HEAD >ignore && echo "# comment" >>ignore &&
$G blame --ignore-revs-file ignore -p f
'
t hist2.blame.rename exact "$hist2_fixture"' &&
git mv f renamed && git commit -qm rename &&
$G blame renamed && $G blame --porcelain renamed
'
t hist2.blame.move exact "$hist2_fixture"' &&
sed -n "5,6p;1,4w temp" f >part && cat part temp >f && git commit -qam move &&
$G blame -M1 -n f
'
t hist2.blame.copy exact "$hist2_fixture"' &&
cp f copy && git add copy && git commit -qm copied &&
$G blame -C -C1 -fn copy
'
t hist2.blame.working exact "$hist2_fixture"' &&
echo changed >>f && $G blame -s f
'
t hist2.blame.space exact "$hist2_fixture"' &&
sed -i "s/  /    /" f && git commit -qam indentation && $G blame -w f
'
t hist2.blame.range-error exact "$hist2_fixture"' && $G blame -L7 f'
t hist2.blame.ignore-error exact "$hist2_fixture"' && $G blame --ignore-rev BAD f'
t hist2.blame.sha256 exact '
git init -q --object-format=sha256 && printf incomplete >f && git add f && git commit -qm root &&
$G blame -l f && $G annotate f && $G blame -p f
'

hist2_chain='
git init -q &&
for i in {1..9}; do
    echo "$i" >>f && git add f && git commit -qm "step $i" && git tag t$i || exit 2
done
hist2_state(){
    for file in .git/BISECT* .git/refs/bisect/*; do
        if test -f "$file"; then echo "$file"; cat "$file"; fi
    done
    git rev-parse HEAD
    cat f
}'
t hist2.bisect.start exact "$hist2_chain"' &&
$G bisect start --no-checkout HEAD t1 && hist2_state &&
$G bisect good && hist2_state && $G bisect bad && hist2_state &&
$G bisect bad && hist2_state && $G bisect log && $G bisect reset'
t hist2.bisect.terms exact "$hist2_chain"' &&
$G bisect start --no-checkout &&
$G bisect old t1 && $G bisect new && $G bisect terms &&
$G bisect terms --term-new && hist2_state'
t hist2.bisect.custom exact "$hist2_chain"' &&
$G bisect start --first-parent --no-checkout --term-new broken --term-old=fixed HEAD t2 -- f &&
$G bisect fixed && $G bisect terms --term-good && hist2_state'
t hist2.bisect.skip exact "$hist2_chain"' &&
$G bisect start --no-checkout t8 t1 && $G bisect skip && hist2_state'
t hist2.bisect.checkout exact "$hist2_chain"' &&
$G bisect start && $G bisect bad && $G bisect good t1 && hist2_state &&
$G bisect good && $G bisect bad && hist2_state &&
$G bisect reset && hist2_state'
t hist2.bisect.run exact "$hist2_chain"' &&
$G bisect start HEAD t1 && $G bisect run grep -q -v . f && hist2_state'
t hist2.bisect.view exact "$hist2_chain"' &&
$G bisect start --no-checkout HEAD t2 && $G bisect view --oneline'
t hist2.bisect.replay exact "$hist2_chain"' &&
git bisect start --no-checkout HEAD t1 >/dev/null &&
git bisect bad >/dev/null && git bisect log >session && git bisect reset &&
$G bisect replay session && hist2_state'
t hist2.bisect.dag exact "$hist2_chain"' &&
git checkout -qb side t3 && echo side >g && git add g && git commit -qm side &&
git checkout -q master && git merge -q --no-edit side &&
$G bisect start --no-checkout HEAD t1 && hist2_state &&
$G bisect reset && $G bisect start --no-checkout --first-parent HEAD t1 && hist2_state'
t hist2.bisect.invalid exact "$hist2_chain"' && $G bisect start BAD --'

t hist2.notes.add exact "$hist2_fixture"' &&
$G notes add -m "alpha" -m "beta" &&
$G notes list && $G notes show && $G notes list HEAD &&
git cat-file -p refs/notes/commits && cat .git/logs/refs/notes/commits'
t hist2.notes.append exact "$hist2_fixture"' &&
$G notes add -m first &&
printf "second  \n\n" | $G notes append -F - --separator=split &&
$G notes show && $G notes edit -m edited && $G notes show &&
git log -3 --oneline refs/notes/commits'
t hist2.notes.copy exact "$hist2_fixture"' &&
$G notes add -m hello HEAD~ && $G notes copy HEAD~ && $G notes list &&
$G notes remove HEAD HEAD~ && $G notes list && git rev-parse refs/notes/commits'
t hist2.notes.prune exact "$hist2_fixture"' &&
$G notes add -m missing 0123456789012345678901234567890123456789 &&
$G notes add -m ok && $G notes prune -n && $G notes prune -v &&
$G notes && git rev-parse refs/notes/commits'
t hist2.notes.overwrite exact "$hist2_fixture"' &&
git notes add -m old && $G notes add -m new'
t hist2.notes.missing exact "$hist2_fixture"' && $G notes show'
t hist2.notes.ref exact "$hist2_fixture"' &&
$G notes --ref=foo add -m custom && $G -c core.notesRef=refs/notes/foo notes get-ref &&
$G notes --ref foo show && $G notes --ref=foo list'
t hist2.notes.log exact "$hist2_fixture"' &&
git notes add -m "one" -m "two" && git notes --ref=review add -m reviewed &&
git config notes.displayRef refs/notes/review &&
$G log -2 && $G show --no-notes HEAD && $G log -1 --notes=review &&
$G log -1 --format="%s %N" --notes --notes=review && $G show -s --notes'
t hist2.notes.sha256 exact '
git init -q --object-format=sha256 && git commit -qm first --allow-empty &&
$G notes add -m ok && $G notes list && $G log -1'
hist2_notes_conflict="$hist2_fixture"' && git notes add -m first -m common && git notes --ref=branch add -m second -m common'
for hist2_strategy in ours theirs union cat_sort_uniq; do
    t "hist2.notes.merge-$hist2_strategy" exact "$hist2_notes_conflict && \$G notes merge -s $hist2_strategy branch"' &&
    $G notes show && git cat-file -p refs/notes/commits'
done
t hist2.notes.manual exact "$hist2_notes_conflict"' &&
$G notes merge branch; echo $?; cat .git/NOTES_MERGE_{PARTIAL,REF,WORKTREE/*} &&
echo resolved >.git/NOTES_MERGE_WORKTREE/$(git rev-parse HEAD) &&
$G notes merge --commit && $G notes show && git cat-file -p refs/notes/commits'
t hist2.notes.abort exact "$hist2_notes_conflict"' &&
$G notes merge branch; echo $?; $G notes merge --abort && $G notes show'

hist2_sides="$hist2_fixture"' &&
git checkout -qb topic HEAD~ && echo side >g && git add g &&
GIT_COMMITTER_DATE="1112912100 -0700" git commit -qm side &&
git checkout -q master'
t hist2.show-branch.default exact "$hist2_sides"' &&
$G show-branch && $G show-branch --list && $G show-branch --color=always master topic'
t hist2.show-branch.base exact "$hist2_sides"' &&
$G show-branch --merge-base master topic && $G show-branch --independent topic master'
t hist2.show-branch.sparse exact "$hist2_sides"' &&
git merge -q --no-edit topic && $G show-branch --sparse master topic && $G show-branch --more=1 master'
t hist2.show-branch.reflog exact "$hist2_sides"' &&
GIT_TEST_DATE_NOW=1251660000 $G show-branch --reflog=2'

t hist2.cherry.patch exact "$hist2_sides"' &&
git cherry-pick topic >/dev/null && $G cherry -v topic && $G cherry --abbrev=5 topic HEAD HEAD~'
t hist2.cherry.tracking exact "$hist2_sides"' &&
git branch --set-upstream-to=topic >/dev/null && $G cherry && $G cherry --abbrev -v'
t hist2.cherry.missing exact "$hist2_sides"' && $G cherry'
t hist2.cherry.invalid exact "$hist2_sides"' && $G cherry bad'
t hist2.whatchanged.raw exact "$hist2_sides"' &&
git merge -q --no-edit topic && $G whatchanged && $G whatchanged --oneline -2'
t hist2.whatchanged.patch exact "$hist2_fixture"' && $G whatchanged -p -1 -- f'

hist2_fetch="$hist2_sides"' &&
printf "%s\t\tbranch \047topic\047 of .\n%s\tnot-for-merge\tmaster\n" "$(git rev-parse topic)" "$(git rev-parse master)" >input'
t hist2.fmt-merge-msg.local exact "$hist2_fetch"' &&
$G fmt-merge-msg <input && $G fmt-merge-msg -F input --log --into-name=next &&
$G fmt-merge-msg -m custom --log=1 <input'
t hist2.fmt-merge-msg.remote exact "$hist2_fetch"' &&
sed "1s/of .$/of upstream/" input | $G fmt-merge-msg --log &&
printf "%s\t\tbranch \047master\047 of .\n" "$(git rev-parse master)" >>input &&
$G fmt-merge-msg --log <input'
t hist2.fmt-merge-msg.invalid exact "$hist2_fixture"' && echo bad | $G fmt-merge-msg'
hist2_tag="$hist2_fixture"' &&
printf "object %s\ntype commit\ntag v1\ntagger A <a@example.com> 123 +0000\n\nrelease\n" "$(git rev-parse HEAD)" >tag'
t hist2.mktag.write exact "$hist2_tag"' &&
id=$($G mktag <tag) && echo "$id" && git cat-file tag "$id"'
t hist2.mktag.kind exact "$hist2_tag"' && sed s/commit/blob/ tag | $G mktag'
t hist2.mktag.tagger exact "$hist2_tag"' && sed "/tagger/d" tag | $G mktag'
t hist2.mktag.warning exact "$hist2_tag"' && sed "/tagger/d" tag | $G mktag --no-strict'
t hist2.mktag.name exact "$hist2_tag"' && sed "s/v1/hi bad/" tag | $G mktag'
t hist2.mktag.malformed exact "$hist2_tag"' && echo bad | $G mktag'

t hist2.merge-tree.clean exact "$hist2_sides"' &&
echo unstaged >>f && cp .git/index index.saved &&
tree=$($G merge-tree --write-tree master topic) && echo "$tree" &&
git ls-tree "$tree" && cmp .git/index index.saved && tail -1 f &&
$G merge-tree --messages --merge-base=master~ master topic'
t hist2.merge-tree.trivial exact "$hist2_sides"' &&
$G merge-tree master~ master topic && $G merge-tree --trivial-merge topic topic master'
hist2_clash="$hist2_sides"' &&
git checkout -q topic && echo changed >f && git commit -qam clash && git checkout -q master'
t hist2.merge-tree.conflict exact "$hist2_clash"' &&
$G merge-tree --write-tree master topic'
t hist2.merge-tree.names exact "$hist2_clash"' &&
$G merge-tree --name-only --no-messages master topic'
t hist2.merge-tree.nul exact "$hist2_clash"' && $G merge-tree -z master topic'
t hist2.merge-tree.stdin exact "$hist2_clash"' &&
printf "master topic~\nmaster~ -- master topic\n" | $G merge-tree --stdin'
t hist2.merge-tree.favor exact "$hist2_clash"' &&
$G merge-tree -X ours master topic && $G merge-tree -Xtheirs master topic'
t hist2.merge-tree.invalid exact "$hist2_sides"' && $G merge-tree --write-tree BAD master'
t hist2.merge-tree.unrelated exact "$hist2_fixture"' &&
git switch -q --orphan new && git commit --allow-empty -qm unrelated &&
$G merge-tree --allow-unrelated-histories new master && $G merge-tree new master'
t hist2.merge-tree.rename exact "$hist2_fixture"' &&
git branch base && git mv f left && echo left >>left && git commit -qam left &&
git checkout -qb topic base && git mv f right && echo right >>right && git commit -qam right &&
$G merge-tree -z master topic'
t hist2.merge-tree.directory exact "$hist2_fixture"' &&
git checkout -qb topic HEAD~ && git rm -q f && mkdir f && echo new >f/item &&
git add f/item && git commit -qm directory && $G merge-tree master topic'
