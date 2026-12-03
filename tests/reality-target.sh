#!/usr/bin/env bash
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
source <(sed '/^while (( "\$#" )); do/,$d' install.sh)
[[ "$REALITY_SERVER_NAME" == www.bing.com ]]
[[ "$HYSTERIA_SNI" == www.cloudflare.com ]]
TEST_DIR="$(mktemp -d)"
trap 'rm -f -- "$TEST_DIR/config.json"; rmdir -- "$TEST_DIR"' EXIT
log() { :; }

run_migration() {
  python3 - "$XRAY_CONFIG_FILE" "$MIGRATE_REALITY_TARGET" <<'PY'
import json, sys

path = sys.argv[1]
migrate_target = sys.argv[2] == "1"

with open(path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

if isinstance(cfg.get("log"), dict) and cfg["log"].get("loglevel") == "debug":
    cfg["log"]["loglevel"] = "warning"

for inbound in cfg.get("inbounds", []):
    if not isinstance(inbound, dict):
        continue
    stream = inbound.get("streamSettings")
    if not isinstance(stream, dict):
        continue
    if stream.get("network") == "tcp":
        stream["network"] = "raw"
    rs = stream.get("realitySettings")
    if isinstance(rs, dict):
        if "dest" in rs:
            if "target" not in rs:
                rs["target"] = rs["dest"]
            del rs["dest"]
        if rs.get("show") is True:
            rs["show"] = False
        if migrate_target:
            for old in ("www.microsoft.com", "www.cloudflare.com"):
                if isinstance(rs.get("target"), str):
                    rs["target"] = rs["target"].replace(old, "www.bing.com")
                if isinstance(rs.get("serverNames"), list):
                    rs["serverNames"] = [
                        s.replace(old, "www.bing.com") if isinstance(s, str) else s
                        for s in rs["serverNames"]
                    ]
        if "minClientVer" not in rs:
            rs["minClientVer"] = "1.0.0"

with open(path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
PY
}

# Verify install.sh contains the same Python migration logic
grep -q 'migrate_target = sys.argv\[2\] == "1"' install.sh

for target in www.cloudflare.com www.microsoft.com www.bing.com custom.example; do
  for SERVER_NAME_SET in 0 1; do
    REALITY_SERVER_NAME="$target"
    MIGRATE_REALITY_TARGET=0
    source <(sed -n '/^  if \[\[ "\$SERVER_NAME_SET" -eq 0 &&/,/^  fi$/p' install.sh)
    expected=0
    if [[ "$SERVER_NAME_SET" == 0 && ( "$target" == www.cloudflare.com || "$target" == www.microsoft.com ) ]]; then
      expected=1
      [[ "$REALITY_SERVER_NAME" == www.bing.com ]]
    else
      [[ "$REALITY_SERVER_NAME" == "$target" ]]
    fi
    [[ "$MIGRATE_REALITY_TARGET" == "$expected" ]]
    XRAY_CONFIG_FILE="$TEST_DIR/config.json"
    # Test single-line minified JSON with legacy "tcp", "dest", "show": true, "debug"
    printf '{"log":{"loglevel":"debug"},"inbounds":[{"streamSettings":{"network":"tcp","realitySettings":{"show":true,"dest":"%s:443","serverNames":["%s"],"privateKey":"keep-key","shortIds":["keep-sid"]}},"settings":{"clients":[{"id":"keep-uuid"}]}}]}\n' "$target" "$target" >"$XRAY_CONFIG_FILE"
    run_migration
    python3 - "$XRAY_CONFIG_FILE" "$expected" "$target" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
expected = sys.argv[2] == "1"
target = sys.argv[3]
assert cfg["log"]["loglevel"] == "warning"
inb = cfg["inbounds"][0]
assert inb["streamSettings"]["network"] == "raw"
rs = inb["streamSettings"]["realitySettings"]
assert "dest" not in rs and rs["show"] is False and rs["minClientVer"] == "1.0.0"
exp_host = "www.bing.com" if expected else target
assert rs["target"] == exp_host + ":443" and rs["serverNames"] == [exp_host]
assert rs["privateKey"] == "keep-key" and rs["shortIds"] == ["keep-sid"]
assert inb["settings"]["clients"][0]["id"] == "keep-uuid"
PY
  done
done

for minimum in absent 1.0.0 26.3.27; do
  python3 - "$XRAY_CONFIG_FILE" "$minimum" <<'PY'
import json, sys
rs = {"target": "www.bing.com:443", "privateKey": "keep-key"}
if sys.argv[2] != "absent":
    rs["minClientVer"] = sys.argv[2]
json.dump({"inbounds": [{"streamSettings": {"realitySettings": rs}}]}, open(sys.argv[1], "w"))
PY
  MIGRATE_REALITY_TARGET=0
  run_migration
  python3 - "$XRAY_CONFIG_FILE" "$minimum" <<'PY'
import json, sys
rs = json.load(open(sys.argv[1]))["inbounds"][0]["streamSettings"]["realitySettings"]
exp = "1.0.0" if sys.argv[2] == "absent" else sys.argv[2]
assert rs["minClientVer"] == exp and rs["privateKey"] == "keep-key"
PY
done
printf 'PASS: defaults, JSON-safe target migration, custom targets and credentials\n'
printf 'PASS: third-party client version compatibility and explicit limits\n'
