# Recompute the digest so corrupt fields reach the parser past the checksum.
for damage in truncated entries words commit xor; do
    t "maint.bitmap-$damage" exit '
    git init -q && echo file >f && git add f && git commit -qm base &&
    git -c pack.writeBitmapLookupTable=false repack -adbq &&
    python3 - '"$damage"' << "PY" &&
import hashlib, pathlib, struct, sys
p, = pathlib.Path(".git/objects/pack").glob("*.bitmap")
data = bytearray(p.read_bytes()[:-20])
mode = sys.argv[1]
if mode == "truncated":
    data = data[:10]
elif mode == "entries":
    struct.pack_into(">I", data, 8, 0xffffffff)
elif mode == "words":
    struct.pack_into(">I", data, 36, len(data))
else:
    pos = 32  # SHA-1 header + pack hash
    for _ in range(4):
        pos += 12 + 8 * struct.unpack_from(">I", data, pos + 4)[0]
    if mode == "commit":
        struct.pack_into(">I", data, pos, 0xffffffff)
    else:
        data[pos + 4] = 1  # first entry has no XOR predecessor
p.chmod(0o600)
p.write_bytes(data + hashlib.sha1(data).digest())
PY
    $G rev-list --use-bitmap-index --count --objects HEAD
    '
done

t maint.cruft-never exact '
git init -q && git commit -qm root --allow-empty &&
echo lost >f && git add f && git commit -qm lost &&
lost=$(git rev-parse HEAD) && git repack -adq &&
git reset --hard -q HEAD^ && git reflog expire --expire=all --all &&
touch -d "2001-01-01 UTC" .git/objects/pack/*.pack &&
$G gc --cruft --prune=never -q &&
git cat-file -p "$lost:f" && git fsck --full --strict &&
$G repack -qd --cruft --cruft-expiration=never &&
git cat-file -p "$lost:f" && git fsck --full --strict &&
git count-objects -v | grep -E "^(count|in-pack|packs|garbage):" &&
mv .git/objects/pack packs && mv .git/objects/info info
'

# Failure must leave the original packs in place (snapshot includes their names).
for damage in loose tree mtimes; do
    t "maint.cruft-bad-$damage" exit '
    git init -q && git commit -qm base --allow-empty && git repack -adq &&
    case '"$damage"' in
      loose)
        id=$(echo orphan | git hash-object -w --stdin) &&
        path=.git/objects/${id:0:2}/${id:2} &&
        chmod u+w "$path" && echo broken >"$path" ;;
      tree)
        printf "100644 x\0short" | git hash-object -w --literally -t tree --stdin ;;
      mtimes)
        echo orphan | git hash-object -w --stdin &&
        git repack --cruft -qd &&
        path=$(echo .git/objects/pack/*.mtimes) &&
        chmod u+w "$path" && echo broken >"$path" ;;
    esac &&
    $G repack -qdn --cruft --cruft-expiration=2.weeks.ago
    '
done
