# The fixture writer is always Git, including in the ZiGit sandbox.
for algo in sha1 sha256; do
    for delta in ref ofs; do
        flag=
        [ "$delta" = ofs ] && flag=--delta-base-offset
        t pack.read.$algo.$delta exact '
            git init -q --object-format='"$algo"' &&
            for i in 1 2 3; do printf "%01000d%s" 0 "$i" >f && git add f && git commit -qm "$i" || exit; done &&
            git tag -am tag v1 &&
            git rev-list --objects --all | git pack-objects '"$flag"' .git/objects/pack/pack &&
            git prune-packed &&
            "$G" cat-file -p v1 &&
            "$G" cat-file -p HEAD^{tree} &&
            "$G" cat-file -p HEAD~2:f &&
            "$G" cat-file -s HEAD:f &&
            "$G" rev-parse --verify "$(git rev-parse --short HEAD)" &&
            "$G" cat-file -e HEAD
        '
    done
done

t pack.prefix.duplicate exact '
    git init -q && printf 142 | git hash-object -w --stdin | git pack-objects --index-version=1 .git/objects/pack/pack &&
    "$G" cat-file -p 8324 && git prune-packed && "$G" cat-file -p 8324
'
t pack.prefix.ambiguous exact '
    git init -q && printf 142 | git hash-object -w --stdin | git pack-objects .git/objects/pack/pack &&
    git prune-packed && b=$(printf 784 | git hash-object -w --stdin) &&
    "$G" rev-parse --short=4 "$b" &&
    "$G" rev-parse -q --verify 8324
'
