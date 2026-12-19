#!/bin/bash
# Real TLS against a local HTTPS server (git-http-backend behind Python ssl), with git as the oracle.
# Usage: tests/tls.sh ZIGIT. Needs openssl and python3. Certificates are throwaway (2 days).
# Each case states what git does and what zigit must do. A case where they differ is a known,
# documented difference: zigit must refuse (fail closed) instead of accepting.
set -u
unset GIT_SSL_NO_VERIFY
Z=$(realpath "$1"); here=$(cd "$(dirname "$0")" && pwd)
command -v openssl >/dev/null && command -v python3 >/dev/null || { echo "tls: openssl and python3 required"; exit 77; }
T=$(mktemp -d); SP=; trap 'kill $SP 2>/dev/null; rm -rf "$T"' EXIT; cd "$T"
q() { openssl "$@" 2>/dev/null; }
q req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=ZiGit Test CA" -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
q req -x509 -newkey rsa:2048 -nodes -keyout other.key -out other.pem -days 2 -subj "/CN=Other CA"
leaf() { # name san days
  printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$2" > "$1.cnf"
  q req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=localhost"
  q x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -out "$1.pem" -days "$3" -extfile "$1.cnf"
}
leaf good "DNS:localhost,IP:127.0.0.1" 2; leaf wrongname "DNS:other.example" 2; leaf expired "DNS:localhost" 0
git init -qb main w && git -C w -c user.name=t -c user.email=t@t commit -q --allow-empty -m one &&
  git -C w -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
mkdir repos && git init -qb main --bare repos/source.git && git -C w push -q ../repos/source.git main
mkdir cadir && cp ca.pem "cadir/$(q x509 -in ca.pem -noout -subject_hash).0"

fail=0
serve() { rm -f port; python3 "$here/tls_server.py" "$T/repos" "$T/$1.pem" "$T/$1.key" "$2" > port 2>err & SP=$!
  for _ in $(seq 60); do [ -s port ] && break; sleep .1; done; P=$(cat port); }
unserve() { kill $SP 2>/dev/null; wait $SP 2>/dev/null; SP=; }
run() { # client host mode -> ok|fail
  local cli=$1 host=$2 mode=$3 c; local -a args=() env=(GIT_TERMINAL_PROMPT=0 no_proxy= NO_PROXY=)
  case $mode in
    ca) args=(-c "http.sslCAInfo=$T/ca.pem");;
    envca) env+=("GIT_SSL_CAINFO=$T/ca.pem");;
    other) args=(-c "http.sslCAInfo=$T/other.pem");;
    capath) args=(-c "http.sslCAPath=$T/cadir");;
    zero) env+=("GIT_SSL_NO_VERIFY=0"); args=(-c http.sslVerify=true);;
    empty) env+=("GIT_SSL_NO_VERIFY=");;
    off) args=(-c http.sslVerify=false);;
    none) ;;
  esac
  if [ "$cli" = git ]; then c=(git); else c=("$Z"); fi
  rm -rf out
  env "${env[@]}" timeout 30 "${c[@]}" "${args[@]}" clone -q "https://$host:$P/source.git" out >/dev/null 2>&1 &&
    [ "$(git -C out rev-list --count HEAD 2>/dev/null)" = 2 ] && echo ok || echo fail
}
check() { # label cert tlsmin host mode want-git want-zigit
  serve "$2" "$3"; local g z; g=$(run git "$4" "$5"); z=$(run zigit "$4" "$5"); unserve
  local note=; [ "$g" != "$z" ] && note="  [documented difference]"
  if [ "$g" != "$6" ] || [ "$z" != "$7" ]; then
    fail=$((fail+1)); echo "FAIL  $1: git=$g (want $6) zigit=$z (want $7)"
  else echo "ok    $1: git=$g zigit=$z$note"; fi
}
check "CA via http.sslCAInfo"    good any localhost ca     ok ok
check "CA via GIT_SSL_CAINFO"    good any localhost envca  ok ok
check "CA via http.sslCAPath"    good any localhost capath ok ok
check "TLS 1.2 only"             good 1.2 localhost ca     ok ok
check "TLS 1.3 only"             good 1.3 localhost ca     ok ok
check "untrusted (no CA given)"  good any localhost none   fail fail
check "wrong CA"                 good any localhost other  fail fail
check "hostname mismatch"        wrongname any localhost ca fail fail
check "expired certificate"      expired any localhost ca fail fail
check "GIT_SSL_NO_VERIFY=0"      wrongname any localhost zero ok ok
check "GIT_SSL_NO_VERIFY empty"  good any localhost empty ok ok
check "http.sslVerify=false"     wrongname any localhost off ok ok
check "connect by IP (SAN IP:)"  good any 127.0.0.1 ca     ok ok
[ $fail = 0 ] && echo "tls: all cases as expected" || { echo "tls: $fail case(s) differ"; exit 1; }
