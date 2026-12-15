#!/bin/bash
#
# client-cert-mtls-qa.sh — Soren suite `client-cert-mtls`.
#
# Proves the rclone behaviour the app's client-certificate (mTLS) feature relies
# on: per-remote `override.client_cert` / `override.client_key` /
# `override.client_pass` / `override.ca_cert` options in a remote's config
# section, with RELATIVE paths resolved against the process working directory.
# Hermetic: a throwaway CA, server cert (SAN 127.0.0.1) and client certs made
# with openssl; a python3 mTLS static-file server (ssl.CERT_REQUIRED) on a random
# loopback port; rclone built from the Enter Space fork into a temp dir (cached
# per fork commit under ~/Library/Caches/EnterSpaceQA, never written into the
# fork). Nothing touches the keychain, the App Group or a real remote.
#
# The same assertions then run a second time against `rclone serve webdav
# --client-ca` (Scripts/mtls-stub.sh, with its own throwaway PKI, webdav
# backend), the server the client-cert-e2e suite and manual verification use.
# RCLONE_CONFIG / RCLONE_CONFIG_PASS from the caller's shell are never used:
# every rclone here is pointed at a temp config.
#
# Exit 0 + "SKIP" when go/openssl/python3 are missing. Exit 1 on any failed
# assertion.
#
# Env: RCLONE_FORK_DIR (default <repo>/../rclone-fork)
set -uo pipefail
unset RCLONE_CONFIG RCLONE_CONFIG_PASS

REPO="$(cd "$(dirname "$0")/.." && pwd)"
FORK="${RCLONE_FORK_DIR:-$REPO/../rclone-fork}"

say() { printf '[client-cert-mtls-qa] %s\n' "$*"; }
die() { say "FAIL: $*"; exit 1; }

for tool in go openssl python3; do
    if ! command -v "$tool" >/dev/null; then
        echo "SKIP: $tool not installed"
        exit 0
    fi
done
if [ ! -f "$FORK/go.mod" ]; then
    echo "SKIP: rclone-fork not found at $FORK (set RCLONE_FORK_DIR)"
    exit 0
fi

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/es-mtls-qa.XXXXXX")"
SERVER_PID=""
STUB_STARTED=""
cleanup() {
    [ -n "$STUB_STARTED" ] && bash "$REPO/Scripts/mtls-stub.sh" stop >/dev/null 2>&1
    [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
    sleep 0.2
    [ -n "$SERVER_PID" ] && kill -9 "$SERVER_PID" 2>/dev/null
    rm -rf "$ROOT"
}
trap cleanup EXIT
mkdir -p "$ROOT/bin" "$ROOT/pki" "$ROOT/www" "$ROOT/cwd/client-certs" "$ROOT/elsewhere"

# --- rclone from the fork (cached per fork commit) ---------------------------
sha="$(git -C "$FORK" rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty="$(git -C "$FORK" status --porcelain -- '*.go' 2>/dev/null | head -1)"
CACHE_BIN="$HOME/Library/Caches/EnterSpaceQA/rclone-fork-$sha"
if [ -n "$dirty" ] || [ ! -x "$CACHE_BIN" ]; then
    mkdir -p "$(dirname "$CACHE_BIN")"
    say "building rclone from the fork ($sha${dirty:+, dirty})"
    (cd "$FORK" && go build -o "$ROOT/bin/rclone" .) || die "fork build failed"
    [ -z "$dirty" ] && cp "$ROOT/bin/rclone" "$CACHE_BIN"
    RCLONE="$ROOT/bin/rclone"
else
    RCLONE="$CACHE_BIN"
fi

# --- PKI ---------------------------------------------------------------------
PKI="$ROOT/pki"
cd "$PKI" || die "cd pki"
ossl() { openssl "$@" >/dev/null 2>&1 || die "openssl $*"; }

cat > ca.ext <<'X'
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
X
cat > server.ext <<'X'
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1,DNS:localhost
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X
cat > client.ext <<'X'
basicConstraints=CA:FALSE
keyUsage=digitalSignature
extendedKeyUsage=clientAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
X

ossl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj "/CN=ES QA CA" -extensions v3_ca -config /dev/stdin <<'X'
[req]
distinguished_name=dn
x509_extensions=v3_ca
prompt=no
[dn]
CN=ES QA CA
[v3_ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
X
ossl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=127.0.0.1"
ossl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 2 -extfile server.ext
# trusted client (signed by the CA)
ossl req -newkey rsa:2048 -nodes -keyout good.key -out good.csr -subj "/CN=es-qa-client"
ossl x509 -req -in good.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out good.crt -days 2 -extfile client.ext
# untrusted client (self-signed)
ossl req -x509 -newkey rsa:2048 -nodes -keyout rogue.key -out rogue.crt -days 2 -subj "/CN=es-qa-rogue" \
    -addext "extendedKeyUsage=clientAuth" -addext "keyUsage=digitalSignature"
# the trusted client's key, encrypted (PKCS#8, AES-256)
PASS="qa-passphrase-1"
ossl pkcs8 -topk8 -v2 aes256 -in good.key -out good-enc.key -passout "pass:$PASS"
grep -q "BEGIN ENCRYPTED PRIVATE KEY" good-enc.key || die "encrypted key was not produced"

# --- mTLS server -------------------------------------------------------------
echo "hello-mtls" > "$ROOT/www/hello.txt"
cat > "$ROOT/server.py" <<'PY'
import http.server, ssl, sys
port, www, crt, key, ca = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k): super().__init__(*a, directory=www, **k)
    def log_message(self, *a): pass
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(crt, key)
ctx.load_verify_locations(ca)
ctx.verify_mode = ssl.CERT_REQUIRED
srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("ready", flush=True)
srv.serve_forever()
PY
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
python3 "$ROOT/server.py" "$PORT" "$ROOT/www" "$PKI/server.crt" "$PKI/server.key" "$PKI/ca.crt" \
    >"$ROOT/server.log" 2>&1 &
SERVER_PID=$!
disown "$SERVER_PID" 2>/dev/null
for _ in $(seq 1 50); do grep -q ready "$ROOT/server.log" 2>/dev/null && break; sleep 0.1; done
grep -q ready "$ROOT/server.log" || die "mTLS server did not start: $(cat "$ROOT/server.log")"

# --- working directory laid out like the App Group container ------------------
CWD="$ROOT/cwd"
cp "$PKI/ca.crt" "$CWD/ca.crt"
cp "$PKI/good.crt" "$CWD/client-certs/good.crt"
cp "$PKI/good.key" "$CWD/client-certs/good.key"
cp "$PKI/good-enc.key" "$CWD/client-certs/good-enc.key"
cp "$PKI/rogue.crt" "$CWD/client-certs/rogue.crt"
cp "$PKI/rogue.key" "$CWD/client-certs/rogue.key"

FAILS=0
PASSES=0
OUT=""
LABEL=""
# run <cwd> <remote> -> sets OUT, returns rclone status
run() { OUT="$(cd "$1" && "$RCLONE" lsf "$2:" --retries 1 --low-level-retries 1 --contimeout 5s --timeout 10s 2>&1)"; }
expect_ok() { # name cwd remote
    if run "$2" "$3" && grep -q '^hello.txt$' <<<"$OUT"; then
        PASSES=$((PASSES+1)); say "PASS  [$LABEL] $1"
    else
        FAILS=$((FAILS+1)); say "FAIL  [$LABEL] $1 — expected listing, got: $(tail -3 <<<"$OUT" | tr '\n' ' ')"
    fi
}
expect_fail() { # name cwd remote pattern
    if run "$2" "$3"; then
        FAILS=$((FAILS+1)); say "FAIL  [$LABEL] $1 — expected failure but listing succeeded"
    elif grep -Eqi "$4" <<<"$OUT"; then
        PASSES=$((PASSES+1)); say "PASS  [$LABEL] $1"
    else
        FAILS=$((FAILS+1)); say "FAIL  [$LABEL] $1 — failed, but not with /$4/: $(tail -3 <<<"$OUT" | tr '\n' ' ')"
    fi
}

# run_assertions <label> <backend type> <url> <cwd> <key passphrase> [extra remote line]
# Every assertion below runs once per server implementation.
run_assertions() {
    LABEL="$1"; local TYPE="$2" URL="$3" CWD="$4" PASS="$5" EXTRA="${6:-}"
    local OBSCURED BADPASS CONF
    OBSCURED="$("$RCLONE" obscure "$PASS")"
    BADPASS="$("$RCLONE" obscure "not-the-passphrase")"
    CONF="$ROOT/rclone-$TYPE.conf"
    cat > "$CONF" <<CONFEOF
[good]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt
override.client_cert = client-certs/good.crt
override.client_key = client-certs/good.key

[nocert]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt

[rogue]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt
override.client_cert = client-certs/rogue.crt
override.client_key = client-certs/rogue.key

[enc]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt
override.client_cert = client-certs/good.crt
override.client_key = client-certs/good-enc.key
override.client_pass = $OBSCURED

[encbad]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt
override.client_cert = client-certs/good.crt
override.client_key = client-certs/good-enc.key
override.client_pass = $BADPASS

[noca]
type = $TYPE
url = $URL
$EXTRA
override.client_cert = client-certs/good.crt
override.client_key = client-certs/good.key

[plainkeys]
type = $TYPE
url = $URL
$EXTRA
override.ca_cert = ca.crt
client_cert = client-certs/good.crt
client_key = client-certs/good.key
CONFEOF
    export RCLONE_CONFIG="$CONF"

    expect_ok   "(a) valid relative-path cert from the right cwd"          "$CWD" good
    expect_fail "(b) no cert is rejected (certificate required)"           "$CWD" nocert "certificate required"
    expect_fail "(c) untrusted client cert is rejected"                    "$CWD" rogue  "tls: (bad certificate|unknown certificate|certificate required|unknown ca)|certificate"
    expect_fail "(d) wrong cwd cannot find the relative cert file"         "$ROOT/elsewhere" good "no such file|cannot find|open "
    expect_ok   "(e1) encrypted key + obscured override.client_pass"       "$CWD" enc
    expect_fail "(e2) encrypted key + wrong client_pass fails"             "$CWD" encbad "decrypt|password|incorrect|x509|pkcs|private key|pem"
    expect_fail "(f) FTP-style plain client_cert is not used by $TYPE"     "$CWD" plainkeys "certificate required"
    expect_fail "(h) without override.ca_cert system trust rejects server" "$CWD" noca "x509|certificate signed by unknown authority|certificate"

    # (g) per-remote scoping, same config + env, back to back
    local ga=1 gb=1
    run "$CWD" good && grep -q '^hello.txt$' <<<"$OUT" && ga=0
    run "$CWD" nocert && gb=0
    if [ $ga -eq 0 ] && [ $gb -ne 0 ] && grep -qi "certificate required" <<<"$OUT"; then
        PASSES=$((PASSES+1)); say "PASS  [$LABEL] (g) override on remote A does not leak to remote B"
    else
        FAILS=$((FAILS+1)); say "FAIL  [$LABEL] (g) per-remote scoping (A ok=$([ $ga -eq 0 ] && echo y || echo n), B rejected=$([ $gb -ne 0 ] && echo y || echo n))"
    fi

    # sanity: the negative cases were the server's doing, not a dead server
    run "$CWD" good || { FAILS=$((FAILS+1)); say "FAIL  [$LABEL] server stopped serving valid clients after the negative cases"; }
}

# 1. the python3 mTLS static-file server (the original run; plain http backend)
run_assertions "python http.server" http "https://127.0.0.1:$PORT" "$CWD" "$PASS"

# --- the same assertions against `rclone serve webdav --client-ca` ------------
# (Scripts/mtls-stub.sh — the server the app is verified against by hand and by
# the client-cert-e2e suite). Its PKI has other file names; map them onto the
# names the assertions use. Backend type is webdav (rclone serve webdav speaks
# WebDAV, not the plain HTTP listing the python server serves).
STUB_SH="$REPO/Scripts/mtls-stub.sh"
[ -x "$STUB_SH" ] || [ -f "$STUB_SH" ] || die "Scripts/mtls-stub.sh is missing"
export MTLS_STUB_DIR="$ROOT/stub" RCLONE
mkdir -p "$MTLS_STUB_DIR"
SPORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
STUB_STARTED=1
bash "$STUB_SH" start --port "$SPORT" >"$ROOT/stub-start.log" 2>&1 || die "mtls-stub start failed: $(cat "$ROOT/stub-start.log")"
bash "$STUB_SH" verify >"$ROOT/stub-verify.log" 2>&1 || die "mtls-stub self-check failed: $(cat "$ROOT/stub-verify.log")"
S="$MTLS_STUB_DIR"
SCWD="$ROOT/cwd-stub"
mkdir -p "$SCWD/client-certs"
cp "$S/ca.crt" "$SCWD/ca.crt"
cp "$S/client.crt" "$SCWD/client-certs/good.crt"
cp "$S/client.key" "$SCWD/client-certs/good.key"
cp "$S/client-encrypted.key" "$SCWD/client-certs/good-enc.key"
cp "$S/untrusted.crt" "$SCWD/client-certs/rogue.crt"
cp "$S/untrusted.key" "$SCWD/client-certs/rogue.key"
SPASS=pw   # the stub's key passphrase
# localhost: the stub certificate's SAN list includes it and 127.0.0.1
run_assertions "rclone serve webdav" webdav "https://localhost:$SPORT" "$SCWD" "$SPASS" "vendor = rclone"

if [ $FAILS -ne 0 ]; then
    say "FAIL — $FAILS assertion(s) failed, $PASSES passed"
    exit 1
fi
say "PASS — $PASSES assertions"
