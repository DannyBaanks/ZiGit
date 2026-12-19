# A fully packed source and a newer loose tip exercise both clone paths.
for layout in packed mixed; do
    t "scale.clone-$layout" exact '
    git init -qb main source &&
    python3 -c "import random, sys; sys.stdout.buffer.write(random.Random(43).randbytes(65536))" >source/data &&
    git -C source add data && git -C source commit -qm initial &&
    git -C source -c pack.compression=0 repack -adq &&
    if test '"$layout"' = mixed; then
        echo more >>source/data && git -C source commit -qam extra
    fi &&
    $G clone -q source copy &&
    cmp source/data copy/data &&
    git -C copy rev-parse HEAD HEAD:data &&
    git -C copy rev-list --objects --all | sort &&
    git -C copy config --local --get remote.origin.url &&
    git -C copy fsck --full --strict &&
    git -C copy status --porcelain &&
    mv copy/.git cloned
    '
done
