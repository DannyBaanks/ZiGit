# helpers.sign-openpgp uses the stock gpg signer when agent sockets work.
# Exercise a real Ed25519 key even where bind(2) is denied. Run GnuPG's
# agent over pipes for GENKEY and PKSIGN. Only frame the resulting bytes
# here, leaving all verification (including the self-signature) to gpg.
sign_ed25519_setup() {
    mkdir -m 700 "$GNUPGHOME" &&
    echo no-autostart >"$GNUPGHOME/gpg.conf" &&
    cat >"$GNUPGHOME/signer" <<'PY' || return 1
#!/usr/bin/env python3
import base64
import hashlib
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import unquote_to_bytes

home = Path(os.environ["GNUPGHOME"])
init = sys.argv[1:] == ["init"]

def agent(command):
    reply = subprocess.check_output(["gpg-agent", "--batch", "--server"],
                                    input=command.encode())
    if not reply.endswith(b"OK\n"):
        raise RuntimeError("gpg-agent command failed")
    return b"".join(unquote_to_bytes(line[2:]) for line in reply.split(b"\n")
                    if line.startswith(b"D "))

def scalar(data, field):
    prefix = b"(1:" + field + b"32:"
    start = data.index(prefix) + len(prefix)
    return data[start:start + 32]

def size(n, width=2):
    return n.to_bytes(width, "big")

def mpi(data):
    return size(int.from_bytes(data, "big").bit_length()) + data.lstrip(b"\0")

def packet(tag, body):
    assert len(body) < 192
    return bytes([0xc0 + tag, len(body)]) + body

if init:
    agent("GENKEY --no-protection\nD (genkey(ecc(curve Ed25519)(flags eddsa)))\nEND\n")
grip, = (home / "private-keys-v1.d").glob("*.key")
pub = scalar(agent(f"READKEY {grip.stem}\n"), b"q")
# Fixed v4 key and signature timestamps make both object IDs reproducible.
stamp = size(1700000000, 4)
curve = bytes.fromhex("092b06010401da470f01")
key = b"\x04" + stamp + b"\x16" + curve + mpi(b"@" + pub)
framed = b"\x99" + size(len(key)) + key
fingerprint = hashlib.sha1(framed).digest()

def signature(payload, kind):
    hashed = b"\x05\x02" + stamp + b"\x16\x21\x04" + fingerprint
    header = bytes([4, kind, 22, 8]) + size(len(hashed)) + hashed
    trailer = b"\x04\xff" + size(len(header), 4)
    digest = hashlib.sha256(payload + header + trailer).digest()
    signed = agent(f"SIGKEY {grip.stem}\nSETHASH 8 {digest.hex()}\nPKSIGN\n")
    issuer = b"\x00\x0a\x09\x10" + fingerprint[-8:]
    return packet(2, header + issuer + digest[:2] +
                  mpi(scalar(signed, b"r")) + mpi(scalar(signed, b"s")))

if init:
    uid = b"ZiGit Test <committer@example.com>"
    cert = signature(framed + b"\xb4" + size(len(uid), 4) + uid, 0x13)
    (home / "public").write_bytes(packet(6, key) + packet(13, uid) + cert)
    print(fingerprint.hex() + ":6:")
else:
    sig = signature(sys.stdin.buffer.read(), 0)
    print("-----BEGIN PGP SIGNATURE-----\n")
    print(base64.encodebytes(sig).decode().strip())
    print("-----END PGP SIGNATURE-----")
    print("[GNUPG:] SIG_CREATED D 22 8 00 1700000000", fingerprint.hex().upper(),
          file=sys.stderr)
PY
    chmod 700 "$GNUPGHOME/signer" &&
    "$GNUPGHOME/signer" init >"$GNUPGHOME/trust" &&
    gpg --batch --import "$GNUPGHOME/public" &&
    gpg --batch --import-ownertrust "$GNUPGHOME/trust" &&
    gpg --batch --check-trustdb
}

if [[ sign-openpgp-ed25519 =~ $FILTER ]] && command -v gpg >/dev/null && command -v gpg-agent >/dev/null; then
    sign_home="$ROOT/pg"
    (export GNUPGHOME="$sign_home"; sign_ed25519_setup) 2>"$ROOT/pg.log" ||
        { cat "$ROOT/pg.log" >&2; exit 1; }
    t sign-openpgp-ed25519 exact '
    export GNUPGHOME="$sign_home"
    git init -q &&
    ln -s "$GNUPGHOME/signer" signer &&
    $G -c gpg.program=./signer commit -q --allow-empty -S -m signed &&
    $G -c gpg.program=./signer tag -sm release v1 &&
    git verify-commit --raw HEAD && git verify-tag --raw v1 &&
    git -c gpg.program=./signer commit -q --allow-empty -S -m reference &&
    git -c gpg.program=./signer tag -sm reference v2 &&
    $G verify-commit -v HEAD && $G verify-tag --raw v2 &&
    $G log --format="%G?|%GT|%GS|%GK|%GF|%GP" &&
    git fsck --strict || { echo "signature failed for $G"; exit 1; }
    git cat-file commit HEAD | sed "s/^reference$/tampered/" >bad &&
    id=$(git hash-object -t commit -w bad) &&
    $G verify-commit --raw "$id"
    '
fi
