# Shared by selfhost.sh and bench.sh. All paths are private to this run.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
root=$PWD
z=$(realpath "$1")
shift
mkdir -p .zig-cache
scratch=$(mktemp -d "$root/.zig-cache/selfhost.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR=$scratch HOME=$scratch/home GIT_CEILING_DIRECTORIES=$scratch
export LC_ALL=C TZ=UTC GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Tester GIT_AUTHOR_EMAIL=test@example.org GIT_AUTHOR_DATE='1893456000 +0000'
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
mkdir "$HOME"
cd "$scratch"

stress() (
    git init -q -b main stress
    cd stress
    python3 - <<'PY' | git fast-import --quiet
import sys
def put(line):
    print(line, flush=True)
def file(path, data):
    put(f'M 100644 inline {path}\ndata {len(data)}')
    sys.stdout.buffer.write(data + b'\n')
deep = 'dir/' * 16
blob = bytearray(bytes(range(256)) * 64)
for i in range(1101):
    if i and i % 200 == 0:
        put(f'commit refs/heads/side\ncommitter A <a@example.org> {1600000000+i*2-1} +0000\ndata 4\nside\nfrom :{i-1}')
        file('side', str(i).encode())
    put(f'commit refs/heads/main\nmark :{i+1}\ncommitter A <a@example.org> {1600000000+i*2} +0000\ndata 4\nstep')
    if i and i % 200 == 0:
        put('merge refs/heads/side')
        file('side', str(i).encode())
    if not i:
        for j in range(2000):
            file(f'files/{j//100}/{j}', f'item {j}\n'.encode())
        file(deep+'name0', b'move me\n')
    elif i % 100 == 0:
        put(f'R {deep}name{i-100} {deep}name{i}')
    blob[i*13] ^= 127
    file('binary', blob)
    file(f'files/{i//100}/{i}', f'edit {i}\n'.encode())
PY
    git reset --hard -q
    git repack -qadf --threads=1 --window=50 --depth=50
    git verify-pack -v .git/objects/pack/*.idx > ../pack-info
    awk '$2=="tree" && $6+0>depth {depth=$6; id=$1} END {if(depth<10) exit 1; print id,depth}' ../pack-info > ../delta
    echo "stress delta $(cat ../delta)"
)
