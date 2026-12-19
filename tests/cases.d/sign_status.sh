# Isolate the status-fd parser from key generation and verifier diagnostics.
sign_status_setup='
git init -q && git commit -qm base --allow-empty &&
git cat-file commit HEAD | sed "/^committer /a gpgsig -----BEGIN PGP SIGNATURE-----\\n -----END PGP SIGNATURE-----" >signed &&
id=$(git hash-object -w -t commit signed) &&
printf "#!/bin/sh\ncat status\nexit \"\${verifier_exit:-0}\"\n" >verifier &&
chmod +x verifier && git config gpg.program ./verifier || exit 2
key=0123456789ABCDEF
fp=0123456789ABCDEF012345670123456789ABCDEF
good="GOODSIG $key Test Signer"
valid="VALIDSIG $fp 2023-11-14 1700000000 0 4 0 22 8 00 $fp"
'

t sign-status-good-only exact "$sign_status_setup"'
printf "[GNUPG:] %s\n" "$good" >status
$G verify-commit --raw "$id"
'

t sign-status-truncated known "$sign_status_setup"'
printf "[GNUPG:] %s\n" NEWSIG "$good" TRUST_FULLY >status
$G verify-commit --raw "$id"
' 'Git 2.43 accepts NEWSIG + GOODSIG with exit 0 even without VALIDSIG. ZiGit requires the OpenPGP fingerprint.'

t sign-status-verdict exact "$sign_status_setup"'
for verdict in GOODSIG BADSIG ERRSIG EXPSIG EXPKEYSIG REVKEYSIG; do
    for trust in TRUST_NEVER TRUST_UNDEFINED TRUST_MARGINAL TRUST_FULLY; do
        printf "[GNUPG:] %s\n" NEWSIG "$verdict $key Test Signer" "$valid" "$trust" >status
        $G verify-commit "$id"
        echo "$verdict $trust $?"
        $G log -1 --format="%G?|%GT|%GS|%GK|%GF|%GP" "$id"
    done
done
'
t sign-status-conflict exact "$sign_status_setup"'
for last in "$good" "BADSIG $key Other" "TRUST_UNKNOWN"; do
    printf "[GNUPG:] %s\n" NEWSIG "$good" "$valid" TRUST_FULLY "$last" >status
    $G verify-commit --raw "$id"
    echo "$?"
    $G log -1 --format="%G?|%GT|%GS|%GK|%GF|%GP" "$id"
done
'
t sign-status-exit exact "$sign_status_setup"'
printf "[GNUPG:] %s\n" NEWSIG "$good" "$valid" TRUST_FULLY >status
verifier_exit=2 $G verify-commit --raw "$id"
'

# Ed25519 is a key algorithm for SSH and OpenPGP, not a gpg.format.
t sign-ed25519-format exact '
git init -q && $G -c gpg.format=ed25519 commit --allow-empty -S -m invalid
'
