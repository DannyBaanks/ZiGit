# A real CMS signature without a trusted root. This exercises gpgsm's
# distinction between a valid signature and a trusted certificate even if
# the environment has no agent. Use one certificate for both implementations.
if command -v openssl >/dev/null && command -v gpgsm >/dev/null; then
t helpers.x509-untrusted exact '
export GNUPGHOME=$ROOT/untrusted
if [[ ! -f $GNUPGHOME/cert ]]; then
    mkdir -m 700 "$GNUPGHOME" &&
    echo no-autostart >"$GNUPGHOME/gpgsm.conf" &&
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
        -subj "/CN=Test/emailAddress=committer@example.com" \
        -keyout "$GNUPGHOME/key" -out "$GNUPGHOME/cert" 2>"$ROOT/gen.log" &&
    gpgsm --batch --import "$GNUPGHOME/cert" 2>>"$ROOT/gen.log" || exit 2
fi
git init -q && git commit -qm initial --allow-empty &&
git cat-file commit HEAD >data &&
openssl cms -sign -binary -noattr -in data -signer "$GNUPGHOME/cert" \
    -inkey "$GNUPGHOME/key" -outform PEM -out cms &&
openssl cms -verify -binary -noverify -inform PEM -in cms -content data -out verified &&
cmp data verified &&
python3 - <<"PY" &&
from pathlib import Path
header, msg = Path("data").read_bytes().split(b"\n\n", 1)
sig = Path("cms").read_bytes().replace(b" CMS-----", b" SIGNED MESSAGE-----")
Path("signed").write_bytes(header + b"\ngpgsig " + sig.rstrip().replace(b"\n", b"\n ") + b"\n\n" + msg)
PY
id=$(git hash-object -w -t commit signed) &&
$G log -1 --format="%G?|%GT|%GS|%GK|%GF|%GP" "$id" &&
$G verify-commit --raw "$id"
'
fi

# Require agent startup, rather than counting a failed sign on both sides as
# success. A fixed signing clock and shared disposable RSA keys make the
# object names comparable as well as the signed payloads and raw status.
helpers_private_sign() {
    local kind=$1 home="$ROOT/g" key
    [[ helpers.sign-$kind =~ $FILTER ]] || return 0
    command -v gpgconf >/dev/null || return 0
    if [[ $kind == openpgp ]]; then
        command -v gpg >/dev/null || return 0
    else
        command -v gpgsm >/dev/null && command -v openssl >/dev/null || return 0
    fi
    mkdir -m 700 -p "$home" || exit 1
    if ! GNUPGHOME="$home" gpgconf --launch gpg-agent 2>"$home/agent.log"; then
        echo "helpers.sign-$kind NOT_DEMONSTRATED (gpg-agent unavailable)" >&2
        return 0
    fi
    (
        export GNUPGHOME="$home"
        if [[ $kind == openpgp ]]; then
            gpg --batch --pinentry-mode loopback --passphrase "" \
                --quick-gen-key "Test <committer@example.com>" rsa2048 sign 0 &&
            gpg --batch --list-secret-keys --with-colons >"$home/keys"
        else
            openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
                -subj "/CN=Test/emailAddress=committer@example.com" \
                -keyout "$home/key" -out "$home/cert" &&
            openssl pkcs12 -export -legacy -inkey "$home/key" -in "$home/cert" \
                -passout pass: -out "$home/identity.p12" &&
            echo | gpgsm --batch --pinentry-mode loopback --passphrase-fd 0 --import "$home/identity.p12" &&
            gpgsm --with-colons -K >"$home/keys" &&
            awk -F: '/^fpr:/ {print $10 " S relax"}' "$home/keys" >"$home/trustlist.txt" &&
            gpgconf --reload gpg-agent
        fi
    ) 2>"$home/setup.log" || { cat "$home/setup.log" >&2; GNUPGHOME="$home" gpgconf --kill gpg-agent; exit 1; }
    key=$(awk -F: '/^fpr:/ {print $10; exit}' "$home/keys")
    [[ -n $key ]] || exit 1
    local clock
    clock=$(date +%s)
    t "helpers.sign-$kind" exact '
    export GNUPGHOME="$home"
    prog=gpg
    if [[ $kind == x509 ]]; then prog=gpgsm; fi
    printf "#!/bin/sh\nexec %s --faked-system-time %s! \"\$@\"\n" "$prog" "$clock" >signer &&
    chmod +x signer && git init -q &&
    git config gpg.format "$kind" &&
    git config "gpg.$kind.program" ./signer &&
    git config user.signingKey "$key" &&
    $G commit -q -S -m signed --allow-empty && $G tag -sm release v1 &&
    git verify-commit --raw HEAD && git verify-tag --raw v1 &&
    git commit -q -S -m reference --allow-empty && git tag -sm reference v2 &&
    $G verify-commit --raw HEAD && $G verify-tag --raw v2 &&
    $G log --format="%G?|%GT|%GS|%GK|%GF|%GP" &&
    git fsck --strict || { echo "signature failed for $G"; exit 1; }
    '
    GNUPGHOME="$home" gpgconf --kill gpg-agent
}
helpers_private_sign openpgp
helpers_private_sign x509
