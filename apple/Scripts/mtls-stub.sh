#!/bin/bash
# mtls-stub.sh — a local mutual-TLS server for verifying Enter Space's client
# certificate support, by hand or from a test.
#
# It runs `rclone serve webdav` over HTTPS with --client-ca, so the server
# REJECTS any client that doesn't present a certificate signed by the stub CA,
# and it generates every identity format the app imports:
#
#   ca.crt / ca.key              the CA (import as the optional CA certificate)
#   server.crt / server.key      the server's identity (signed by the CA)
#   client.crt + client.key      PEM pair                      -> "PEM Files"
#   client-combined.pem          cert + key in one file
#   client-encrypted.key         same key, PKCS#8, passphrase "pw"
#   client.p12                   PKCS#12 bundle, passphrase "testpw" -> "PKCS#12"
#   untrusted.crt / untrusted.key  self-signed, NOT from the CA (must be rejected)
#   www/hello.txt                the file the server hosts
#
# Usage:
#   Scripts/mtls-stub.sh start  [--port N] [--bind ADDR] [--san DNS:name,IP:1.2.3.4]
#   Scripts/mtls-stub.sh stop
#   Scripts/mtls-stub.sh status      # URL, directory, how to use it in the app
#   Scripts/mtls-stub.sh verify      # prove the stub itself: good cert in, others out
#   Scripts/mtls-stub.sh env         # KEY=value lines for test harnesses
#
# Environment: MTLS_STUB_DIR (default ~/Library/Caches/EnterSpaceQA/mtls-stub),
# RCLONE (default: rclone on PATH). Needs openssl and rclone.
#
# Reaching it: the Mac app and the iOS/tvOS simulators use 127.0.0.1. A real
# device needs the Mac's LAN or Tailscale address: start with --bind 0.0.0.0 and
# --san IP:<that address> so the server certificate matches the name used.

set -u
DIR="${MTLS_STUB_DIR:-$HOME/Library/Caches/EnterSpaceQA/mtls-stub}"
RCLONE_BIN="${RCLONE:-rclone}"
PORT=18543
BIND=127.0.0.1
EXTRA_SAN=""
CMD="${1:-status}"; shift || true
while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    --bind) BIND="$2"; shift 2 ;;
    --san)  EXTRA_SAN="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

PIDFILE="$DIR/server.pid"
CONF="$DIR/stub.conf"          # remembers port/bind between commands
CLIENT_PASS_P12=testpw
CLIENT_PASS_KEY=pw

need() { command -v "$1" >/dev/null 2>&1 || { echo "SKIP: $1 not installed"; exit 0; }; }

gen() {
  mkdir -p "$DIR/www"; cd "$DIR" || exit 1
  [ -f ca.crt ] && [ -f client.p12 ] && [ -f server.crt ] && [ -z "$EXTRA_SAN" ] && return 0
  rm -f ca.* server.* client* untrusted.* ext.cnf
  echo "hello from the mTLS stub" > www/hello.txt
  ec() { openssl ecparam -name prime256v1 -genkey -noout -out "$1" 2>/dev/null; }
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca.key -out ca.crt \
    -subj "/CN=ES mTLS Stub CA" -days 825 2>/dev/null
  SAN="DNS:localhost,IP:127.0.0.1,IP:::1"; [ -n "$EXTRA_SAN" ] && SAN="$SAN,$EXTRA_SAN"
  ec server.key
  openssl req -new -key server.key -subj "/CN=localhost" -out server.csr 2>/dev/null
  printf "subjectAltName=%s\nextendedKeyUsage=serverAuth\n" "$SAN" > ext.cnf
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 825 -extfile ext.cnf 2>/dev/null
  ec client.key
  openssl req -new -key client.key -subj "/CN=ES Stub Client" -out client.csr 2>/dev/null
  printf "extendedKeyUsage=clientAuth\n" > cext.cnf
  openssl x509 -req -in client.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out client.crt -days 825 -extfile cext.cnf 2>/dev/null
  cat client.crt client.key > client-combined.pem
  openssl pkcs8 -topk8 -in client.key -v2 aes256 -passout "pass:$CLIENT_PASS_KEY" -out client-encrypted.key 2>/dev/null
  # -legacy: Apple's SecPKCS12Import reads the classic algorithms everywhere.
  openssl pkcs12 -export -legacy -inkey client.key -in client.crt -certfile ca.crt -passout "pass:$CLIENT_PASS_P12" -out client.p12 2>/dev/null \
    || openssl pkcs12 -export -inkey client.key -in client.crt -certfile ca.crt -passout "pass:$CLIENT_PASS_P12" -out client.p12
  ec untrusted.key
  openssl req -x509 -key untrusted.key -subj "/CN=ES Untrusted Client" -days 825 -out untrusted.crt 2>/dev/null
  rm -f server.csr client.csr cext.cnf ca.srl
  chmod 600 ./*.key client-combined.pem client.p12 ca.key
}

running() { [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

url() { echo "https://localhost:$PORT"; }

load_conf() { [ -f "$CONF" ] && . "$CONF"; }

start() {
  need openssl; need "$RCLONE_BIN"
  if running; then load_conf; echo "already running: $(url)"; return 0; fi
  gen
  cd "$DIR" || exit 1
  # A private, empty config: never read the user's real rclone.conf (an RCLONE_CONFIG in
  # the environment points at the app's, which a sandboxed shell can't even open).
  : > "$DIR/stub.rclone.conf"
  env -u RCLONE_CONFIG -u RCLONE_CONFIG_PASS nohup "$RCLONE_BIN" --config "$DIR/stub.rclone.conf" \
    serve webdav "$DIR/www" --addr "$BIND:$PORT" \
    --cert server.crt --key server.key --client-ca ca.crt > server.log 2>&1 &
  echo $! > "$PIDFILE"
  printf "PORT=%s\nBIND=%s\n" "$PORT" "$BIND" > "$CONF"
  for _ in $(seq 1 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && { echo "started: $(url)  (pid $(cat "$PIDFILE"))"; return 0; }
    sleep 0.2
  done
  echo "server did not come up; see $DIR/server.log" >&2; tail -5 server.log >&2; exit 1
}

stop() {
  if running; then kill "$(cat "$PIDFILE")" 2>/dev/null; echo "stopped"; else echo "not running"; fi
  rm -f "$PIDFILE"
}

status() {
  load_conf
  if running; then echo "RUNNING  $(url)  (pid $(cat "$PIDFILE"))"; else echo "NOT RUNNING"; fi
  cat <<EOF

Files:    $DIR
Hosts:    $DIR/www/hello.txt

Verify the app, end to end:
 1. Start the stub:      Scripts/mtls-stub.sh start
 2. In Enter Space: Settings > Client Certificates > Import…
      PEM Files:  certificate = client.crt, key = client.key   (name it "stub")
      PKCS#12:    client.p12, passphrase $CLIENT_PASS_P12
      Encrypted:  client.crt + client-encrypted.key, passphrase $CLIENT_PASS_KEY
      CA (optional): ca.crt
 3. Add a WebDAV remote:  URL $(url)  (vendor Other), then Edit > Client Certificate = "stub".
    Without the CA it will fail with an unknown-authority error; import ca.crt as the
    certificate's CA bundle (or trust ca.crt) to get a clean connection.
 4. Browse the remote: hello.txt should list. Set the certificate to None: it must
    fail with "certificate required". Choose untrusted.crt/.key: it must be rejected.
EOF
}

verify() {
  need openssl; need curl
  running || start
  load_conf; cd "$DIR" || exit 1
  fail=0
  chk() { # name want got
    if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (wanted $2, got $3)"; fail=1; fi
  }
  base=(curl -s -o /dev/null -w "%{http_code}" --cacert ca.crt)
  code=$("${base[@]}" --cert client.crt --key client.key "$(url)/hello.txt"); chk "trusted client cert is served" 200 "$code"
  code=$("${base[@]}" "$(url)/hello.txt" 2>/dev/null); chk "no client cert is rejected" 000 "$code"
  code=$("${base[@]}" --cert untrusted.crt --key untrusted.key "$(url)/hello.txt" 2>/dev/null); chk "untrusted client cert is rejected" 000 "$code"
  [ "$fail" = 0 ] && echo "stub OK" || { echo "stub FAILED"; exit 1; }
}

env_out() {
  load_conf
  cat <<EOF
MTLS_STUB_DIR=$DIR
MTLS_STUB_URL=$(url)
MTLS_STUB_CA=$DIR/ca.crt
MTLS_STUB_CLIENT_CERT=$DIR/client.crt
MTLS_STUB_CLIENT_KEY=$DIR/client.key
MTLS_STUB_CLIENT_KEY_ENCRYPTED=$DIR/client-encrypted.key
MTLS_STUB_CLIENT_KEY_PASS=$CLIENT_PASS_KEY
MTLS_STUB_P12=$DIR/client.p12
MTLS_STUB_P12_PASS=$CLIENT_PASS_P12
MTLS_STUB_UNTRUSTED_CERT=$DIR/untrusted.crt
MTLS_STUB_UNTRUSTED_KEY=$DIR/untrusted.key
EOF
}

case "$CMD" in
  start)  start ;;
  stop)   stop ;;
  status) status ;;
  verify) verify ;;
  env)    gen; env_out ;;
  *) echo "usage: $0 start|stop|status|verify|env" >&2; exit 2 ;;
esac
