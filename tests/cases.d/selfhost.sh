# Adjacent keys, odd-length bounds and an ambiguous prefix in a single cached index.
t selfhost.packed-prefix exact '
    git init -q &&
    a=$(printf 142 | git hash-object -w --stdin) &&
    b=$(printf 784 | git hash-object -w --stdin) &&
    printf "%s\n" "$a" "$b" | git pack-objects .git/objects/pack/pack &&
    git prune-packed &&
    "$G" rev-parse 83248 83249 83248 &&
    "$G" rev-parse -q --verify 8324
'
