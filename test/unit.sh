#!/usr/bin/env bash
# Fast checks of single installer functions, no Docker: bash test/unit.sh
# Each function is taken from install.sh as is; the programs it calls are replaced by stubs.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
pass=0 fail=0
ok()  { echo "  PASS  $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }
fn() { sed -n "/^$1() {/,/^}/p" "$HERE/../install.sh"; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# gen_cdn_encryption with a fake "xray vlessenc"; prints the resulting variables.
run_gen() { # stub-output
  printf '%s\n' "$1" >"$tmp/out.txt"
  printf '#!/bin/sh\ncat "%s"\n' "$tmp/out.txt" >"$tmp/xray"; chmod +x "$tmp/xray"
  bash -c "
    set -Eeuo pipefail
    warn() { echo \"WARN: \$*\" >&2; }
    die() { echo \"DIE: \$*\" >&2; exit 1; }
    XRAY_BIN='$tmp/xray' CDN_ENCRYPTION=yes CDN_PATH='' VLESS_DEC='' VLESS_ENC=''
    $(fn gen_cdn_encryption)
    gen_cdn_encryption
    echo \"enc=\$CDN_ENCRYPTION dec=\$VLESS_DEC cli=\$VLESS_ENC path=\$CDN_PATH\"
  " 2>&1
}

echo "== gen_cdn_encryption"
good='Authentication: X25519, not Post-Quantum
"decryption": "mlkem768x25519plus.native.600s.SERVERKEY"
"encryption": "mlkem768x25519plus.native.0rtt.CLIENTKEY"
Authentication: ML-KEM-768, Post-Quantum
"decryption": "mlkem768x25519plus.native.600s.MLKEMSERVER"
"encryption": "mlkem768x25519plus.native.0rtt.MLKEMCLIENT"'
out=$(run_gen "$good"); rc=$?
if [[ $rc == 0 && $out == *"enc=yes dec=mlkem768x25519plus.random.600s.SERVERKEY cli=mlkem768x25519plus.random.0rtt.CLIENTKEY path=/api/"* ]]; then
  ok "X25519 pair taken, switched to random"
else bad "X25519 pair taken, switched to random: rc=$rc $out"; fi

out=$(run_gen "unexpected output"); rc=$?
if [[ $rc == 0 && $out == *"enc=no"* && $out == *WARN:* && $out != *DIE:* ]]; then
  ok "unreadable vlessenc output: warning, encryption stays off, install goes on"
else bad "unreadable vlessenc output: warning, encryption stays off, install goes on: rc=$rc $out"; fi

echo
echo "== $pass passed, $fail failed"
[[ $fail == 0 ]]
