# shellcheck shell=bash disable=SC2016
# Real linked worktrees, including the administrative files Git creates.
linked_refs() {
    ref_history "$@" &&
    git worktree add -q -b topic ../wt &&
    cd ../wt &&
    common=$(git rev-parse --git-common-dir) &&
    admin=$(git rev-parse --git-dir)
}

t refsfaults.paths exact 'linked_refs && mkdir nested && cd nested &&
    $G rev-parse --git-dir --git-common-dir --absolute-git-dir --show-toplevel --show-prefix --is-inside-work-tree --is-bare-repository &&
    for p in HEAD index config objects packed-refs refs/heads/topic logs/HEAD logs/refs/heads/topic refs/worktree/x refs/bisect/x refs/rewritten/x; do
        $G rev-parse --git-path "$p" || exit 1
    done'

t refsfaults.objects exact 'linked_refs sha256 && git pack-refs --all &&
    $G rev-parse HEAD HEAD^ v1^{} :hello.txt &&
    $G cat-file -p HEAD:sub/inner.txt && $G cat-file -p "${c1:0:12}" &&
    $G cat-file -t v1 && $G cat-file -p refs/heads/topic'

t refsfaults.head exact 'linked_refs && git pack-refs --all &&
    $G update-ref -m back HEAD "$c1" "$c2" && $G symbolic-ref --short HEAD &&
    $G rev-parse HEAD HEAD@{1} topic@{1} master &&
    cat "$admin"/{HEAD,logs/HEAD} "$common"/{HEAD,logs/HEAD,refs/heads/topic,logs/refs/heads/topic} &&
    git -C ../r rev-parse HEAD topic'

t refsfaults.symbolic exact 'linked_refs && git branch other HEAD^ &&
    $G symbolic-ref -m switch HEAD refs/heads/other && $G symbolic-ref HEAD &&
    $G update-ref refs/heads/other "$c2" &&
    cat "$admin"/{HEAD,logs/HEAD} "$common"/{HEAD,logs/HEAD,logs/refs/heads/other}'

t refsfaults.private exact 'linked_refs && git -C ../r update-ref refs/bisect/good "$c1" &&
    git -C ../r update-ref refs/worktree/hidden "$c1" &&
    for p in refs/bisect/good refs/worktree/x refs/rewritten/name; do
        $G update-ref --create-reflog "$p" HEAD &&
        $G rev-parse "$p" "$p@{0}" && cat "$admin/$p" "$admin/logs/$p" || exit 1
    done &&
    $G for-each-ref && git -C ../r show-ref &&
    $G update-ref -d refs/worktree/x && $G show-ref'

t refsfaults.batch exact 'linked_refs && git pack-refs --all &&
    printf "update refs/worktree/one HEAD\\nupdate refs/heads/sub/a HEAD^\\ndelete refs/tags/v1\\n" |
    $G update-ref --stdin && cat "$common/packed-refs" "$common/refs/heads/sub/a" "$admin/refs/worktree/one" &&
    git show-ref && git -C ../r show-ref'

t refsfaults.detached exact 'ref_history && git worktree add -q --detach ../wt HEAD^ &&
    cd ../wt && admin=$(git rev-parse --git-dir) &&
    $G update-ref HEAD master && $G rev-parse HEAD HEAD@{1} &&
    cat "$admin"/{HEAD,logs/HEAD} && $G symbolic-ref -q HEAD'

t refsfaults.lock exact 'linked_refs && echo keep >"$common/refs/heads/topic.lock" &&
    $G update-ref HEAD HEAD^; echo $?; cat "$common/refs/heads/topic.lock" "$admin/logs/HEAD"'

t refsfaults.absolute-common exact 'linked_refs &&
    printf "%s\n" "$common" >"$admin/commondir" &&
    git -C ../r config core.logAllRefUpdates false &&
    $G update-ref refs/heads/no-auto-log HEAD && $G rev-parse --git-common-dir no-auto-log &&
    blob=$(echo linked | $G hash-object -w --stdin) && git -C ../r cat-file -p "$blob"'

t refsfaults.private-lock exact 'linked_refs &&
    mkdir -p "$admin/refs/worktree" && echo keep >"$admin/refs/worktree/x.lock" &&
    printf "update refs/heads/side HEAD\nupdate refs/worktree/x HEAD\n" | $G update-ref --stdin
    echo $?; cat "$admin/refs/worktree/x.lock"; git show-ref'
