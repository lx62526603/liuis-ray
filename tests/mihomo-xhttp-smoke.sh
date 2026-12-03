#!/usr/bin/env bash
# End-to-end XHTTP + REALITY handshake and HTTP payload test using real Xray server + real Mihomo client.
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
source ./install-xhttp.sh

XRAY_BIN="$(realpath -- "${1:?Usage: bash tests/mihomo-xhttp-smoke.sh /path/to/xray /path/to/mihomo}")"
MIHOMO_BIN="$(realpath -- "${2:?Usage: bash tests/mihomo-xhttp-smoke.sh /path/to/xray /path/to/mihomo}")"

TEST_DIR="$(mktemp -d "$PWD/.mihomo-smoke.XXXXXX")"
xray_pid=''; mihomo_pid=''; http_pid=''
cleanup() {
  local pid resolved
  for pid in "$xray_pid" "$mihomo_pid" "$http_pid"; do
    [[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true
  done
  resolved="$(realpath -m -- "$TEST_DIR")"
  case "$resolved" in "$PWD"/.mihomo-smoke.*) rm -rf -- "$resolved" ;; esac
}
trap cleanup EXIT

uuid="$("$XRAY_BIN" uuid)"
"$XRAY_BIN" x25519 >"$TEST_DIR/keys"
private="$(awk -F': ' '/^PrivateKey:/ {print $2}' "$TEST_DIR/keys")"
public="$(awk -F': ' '/^(Password|PublicKey)( \(PublicKey\))?:/ {print $2; exit}' "$TEST_DIR/keys")"

server_port="$(choose_port 0)"
mihomo_socks_port="$(choose_port 0)"
http_port="$(choose_port 0)"
sni="${SMOKE_TARGET:-www.bing.com}"

render_config - "$TEST_DIR/state.json" "$TEST_DIR/server.json" "$server_port" 127.0.0.1 "$sni" test "$uuid" "$private" "$public" 0123456789abcdef
CONFIG_DIR="$TEST_DIR"
MAIN_STATE_FILE="$TEST_DIR/absent-state.env"
uri="$(show_link | tail -1)"

python3 - "$TEST_DIR" "$http_port" "$mihomo_socks_port" "$uri" <<'PY'
import base64, json, pathlib, sys

p = pathlib.Path(sys.argv[1])
http_port = int(sys.argv[2])
socks_port = int(sys.argv[3])
uri = sys.argv[4]

server = json.load(open(p / "server.json"))
server["outbounds"][0]["settings"] = {
    "finalRules": [{"action": "allow", "network": "tcp", "ip": ["127.0.0.1/32"], "port": http_port}]
}
json.dump(server, open(p / "server.json", "w"), indent=2)

(p / "sub.txt").write_text(base64.b64encode(uri.encode()).decode(), encoding="utf-8")
(p / "mihomo.yaml").write_text(f"""mixed-port: {socks_port}
log-level: info
tun:
  enable: false
proxy-providers:
  p1:
    type: file
    path: ./sub.txt
proxy-groups:
- name: PROXY
  type: select
  use:
  - p1
rules:
- MATCH,PROXY
""", encoding="utf-8")
PY

"$XRAY_BIN" run -test -config "$TEST_DIR/server.json" >/dev/null
python3 - "$http_port" <<'PY' >"$TEST_DIR/http.log" 2>&1 &
import http.server, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"mihomo-xhttp-smoke-ok")
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
http_pid=$!

"$XRAY_BIN" run -config "$TEST_DIR/server.json" >"$TEST_DIR/xray.log" 2>&1 &
xray_pid=$!
"$MIHOMO_BIN" -d "$TEST_DIR" -f "$TEST_DIR/mihomo.yaml" >"$TEST_DIR/mihomo.log" 2>&1 &
mihomo_pid=$!

sleep 2
if ! curl -fsS --proxy "socks5h://127.0.0.1:$mihomo_socks_port" --noproxy '' \
  --connect-timeout 15 --max-time 30 "http://127.0.0.1:$http_port/" -o "$TEST_DIR/response"; then
  cat "$TEST_DIR/xray.log" "$TEST_DIR/mihomo.log" >&2
  exit 1
fi
grep -q '^mihomo-xhttp-smoke-ok$' "$TEST_DIR/response"
printf 'PASS: Mihomo parsed native XHTTP+REALITY URI and completed end-to-end HTTP payload\n'
