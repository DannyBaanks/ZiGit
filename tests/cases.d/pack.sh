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

for algo in sha1 sha256; do
    fixture='git init -q --object-format='"$algo"' &&
        for i in 1 2 3 4; do printf "%01000d%s" 0 "$i" | git hash-object -w --stdin || exit; done >ids &&
        git pack-objects --stdout <ids >p.pack && '
    for fmt in 1 2 2,12; do
        t pack.index.$algo.$fmt exact "$fixture"'
            git index-pack --index-version='"$fmt"' -o ref.idx p.pack &&
            "$G" index-pack --index-version='"$fmt"' -o p.idx p.pack &&
            cmp ref.idx p.idx && cmp ref.rev p.rev &&
            "$G" show-index <p.idx && "$G" verify-pack -v p.idx &&
            "$G" verify-pack -s p.pack && "$G" index-pack --verify p.pack
        '
    done
    t pack.stdin.$algo exact "$fixture"'
        "$G" index-pack --stdin <p.pack &&
        git index-pack -o ref.idx p.pack &&
        cmp ref.idx .git/objects/pack/*.idx && cmp ref.rev .git/objects/pack/*.rev &&
        "$G" count-objects -v && git prune-packed && "$G" count-objects -v
    '
    t pack.unpack.$algo exact "$fixture"'
        git init -q --object-format='"$algo"' fresh && cd fresh &&
        "$G" unpack-objects -n <../p.pack && git count-objects &&
        "$G" unpack-objects -q <../p.pack &&
        while read id; do git cat-file -p "$id" || exit; done <../ids
    '
    t pack.write.$algo exact "$fixture"'
        "$G" pack-objects --stdout --window=0 <ids >plain.pack &&
        git index-pack plain.pack >/dev/null && git verify-pack plain.idx &&
        "$G" pack-objects --stdout --depth=2 <ids >delta.pack &&
        git index-pack delta.pack >/dev/null && git verify-pack -v delta.idx | grep -q "chain length" &&
        sum=$("$G" pack-objects --delta-base-offset named <ids) &&
        git verify-pack -v named-$sum.idx | grep -q "chain length" &&
        git index-pack -o check.idx named-$sum.pack >/dev/null &&
        cmp check.idx named-$sum.idx && cmp check.rev named-$sum.rev &&
        git init -q --object-format='"$algo"' fresh && cd fresh &&
        git unpack-objects <../named-$sum.pack && git fsck --strict &&
        while read id; do git cat-file -p "$id" || exit; done <../ids
    '
done
t pack.no-rev exact '
    git init -q && git config pack.writeReverseIndex false &&
    git pack-objects --stdout </dev/null >e.pack &&
    "$G" index-pack e.pack && test ! -e e.rev && "$G" verify-pack -v e.idx
'
t pack.corrupt exit '
    git init -q && git pack-objects --stdout </dev/null >p.pack &&
    git index-pack p.pack && printf x >>p.pack &&
    "$G" verify-pack -v p.idx
'
t pack.keep exact '
    git init -q && echo foo | git hash-object -w --stdin | git pack-objects --stdout >p.pack &&
    "$G" index-pack --stdin --keep=first <p.pack &&
    "$G" index-pack --stdin --keep=second <p.pack &&
    cat .git/objects/pack/*.keep &&
    "$G" index-pack --promisor=why p.pack && cat p.promisor
'
t pack.garbage exact '
    git init -q && echo garbage >.git/objects/pack/unknown && "$G" count-objects -v
'
t pack.truncated exact '
    git init -q && git pack-objects --stdout </dev/null | head -c 12 >short.pack &&
    "$G" index-pack short.pack 2>err
    rc=$?
    cat err >&2
    test ! -e short.idx && test ! -e short.rev && echo rejected
    exit "$rc"
'
t pack.crc exit '
    git init -q && echo foo | git hash-object -w --stdin | git pack-objects --stdout >p.pack &&
    git index-pack p.pack && chmod +w p.idx &&
    python3 -c "import hashlib,pathlib; p=pathlib.Path(\"p.idx\"); b=bytearray(p.read_bytes()[:-20]); b[1052]^=1; p.write_bytes(b+hashlib.sha1(b).digest())" &&
    "$G" verify-pack p.idx
'
t pack.existing exact '
    git init -q && git pack-objects --stdout </dev/null >input &&
    echo original >existing.pack &&
    "$G" index-pack --stdin existing.pack <input
    rc=$?
    cat existing.pack
    test ! -e existing.idx && test ! -e existing.rev && echo preserved
    exit "$rc"
'
