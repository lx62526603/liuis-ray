#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

CONFIG_DIR=/etc/liuis-ray-xhttp
BIN_DIR=/usr/local/lib/liuis-ray-xhttp
UNIT_FILE=/etc/systemd/system/liuis-ray-xhttp.service
CLI_FILE=/usr/local/sbin/liuisray-xhttp
MAIN_STATE_FILE=/etc/liuis-ray/state.env
MAIN_XRAY_BIN=/usr/local/bin/xray
SERVICE=liuis-ray-xhttp.service
ACCOUNT=liuis-ray-xhttp
PINNED_XRAY_VERSION=26.7.28
SCRIPT_FILE="$(realpath -- "${BASH_SOURCE[0]}")"

die() { printf '[liuisray-xhttp] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[liuisray-xhttp] %s\n' "$*"; }

validate_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
validate_port_range() {
  [[ "$1" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]] || return 1
  local lo="${BASH_REMATCH[1]}" hi="${BASH_REMATCH[2]}"
  (( 10#$lo >= 1 && 10#$lo <= 10#$hi && 10#$hi <= 65535 ))
}

pinned_metadata() {
  case "$1" in
    Xray-linux-64.zip)
      printf 'v%s\nhttps://github.com/XTLS/Xray-core/releases/download/v%s/%s\n8195d909f1109b8f3d99eefe401a3c451d7bf4af71f24d3815420f77e5dd2a40\n' \
        "$PINNED_XRAY_VERSION" "$PINNED_XRAY_VERSION" "$1"
      ;;
    Xray-linux-arm64-v8a.zip)
      printf 'v%s\nhttps://github.com/XTLS/Xray-core/releases/download/v%s/%s\nf5698bb218ada3b4022db26fafc39601c5f53b46b19eb76c9616325985807501\n' \
        "$PINNED_XRAY_VERSION" "$PINNED_XRAY_VERSION" "$1"
      ;;
    *) die "Unsupported asset: $1" ;;
  esac
}

choose_port() {
  python3 - "$1" <<'PY'
import random, socket, sys
arg = sys.argv[1]
if '-' in arg:
    lo, hi = map(int, arg.split('-', 1))
    candidates = list(range(lo, hi + 1)) if hi - lo <= 5000 else [random.randint(lo, hi) for _ in range(300)]
    random.shuffle(candidates)
    for port in candidates[:300]:
        try:
            with socket.socket() as s:
                s.bind(('0.0.0.0', port))
                print(port)
                sys.exit(0)
        except OSError:
            continue
    sys.exit('No free TCP port found in range ' + arg)
else:
    with socket.socket() as s:
        s.bind(('0.0.0.0', int(arg)))
        print(s.getsockname()[1])
PY
}

release_metadata() {
  python3 - "$1" "$2" <<'PY'
import json,re,sys
release=json.load(open(sys.argv[1]))
tag=release['tag_name']
assert not release.get('draft') and not release.get('prerelease'), 'Expected official release'
assert re.fullmatch(r'v[0-9]+(?:\.[0-9]+)+',tag), 'Invalid release tag'
asset=next(a for a in release['assets'] if a['name']==sys.argv[2])
digest=asset.get('digest','')
assert re.fullmatch(r'sha256:[0-9a-f]{64}',digest), 'Official SHA-256 is missing'
url=asset['browser_download_url']
assert url=='https://github.com/XTLS/Xray-core/releases/download/'+tag+'/'+sys.argv[2], 'Unexpected asset URL'
print(tag); print(url); print(digest[7:])
PY
}

render_config() {
  python3 - "$@" <<'PY'
import json,re,sys,ipaddress,uuid
old,out,config,port,address,sni,version,newuuid,private,public,sid=sys.argv[1:12]
name=sys.argv[12] if len(sys.argv)>12 else ''
if old!='-':
    state=json.load(open(old))
    if not sni and state.get('sni') in ('www.cloudflare.com','www.microsoft.com'):
        state['sni']='www.bing.com'
        print('[liuisray-xhttp] Migrating saved REALITY SNI to www.bing.com; re-import client link.')
else:
    state=dict(uuid=newuuid,private_key=private,public_key=public,short_id=sid,path='/'+str(uuid.uuid4())+'/',sni=sni or 'www.bing.com')
if sni: state['sni']=sni
if name: state['name']=name
if state.get('name'):
    assert re.fullmatch(r'[A-Za-z0-9._-]{1,48}',state['name']), 'Invalid node name'
address=address or state.get('address','')
try: ipaddress.ip_address(address)
except ValueError:
    assert re.fullmatch(r'(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}',address), 'Invalid public address'
state.update(address=address,port=int(port),version=version)
assert 1<=state['port']<=65535
uuid.UUID(state['uuid'])
assert all(re.fullmatch(r'[A-Za-z0-9_-]{43}',state[k]) for k in ['private_key','public_key'])
assert re.fullmatch(r'[0-9a-f]{16}',state['short_id'])
assert re.fullmatch(r'/[A-Za-z0-9/-]+/',state['path'])
assert re.fullmatch(r'[A-Za-z0-9.-]+',state['sni'])
stream=dict(network='xhttp',security='reality',xhttpSettings=dict(path=state['path'],mode='auto'),realitySettings=dict(show=False,minClientVer='1.0.0',target=state['sni']+':443',serverNames=[state['sni']],privateKey=state['private_key'],shortIds=[state['short_id']]))
cfg=dict(log=dict(loglevel='warning'),inbounds=[dict(tag='vless-xhttp-reality',listen='0.0.0.0',port=state['port'],protocol='vless',settings=dict(clients=[dict(id=state['uuid'])],decryption='none'),streamSettings=stream)],outbounds=[dict(protocol='freedom',tag='direct')])
for path,data in [(out,state),(config,cfg)]:
    with open(path,'w') as f: json.dump(data,f,indent=2); f.write('\n')
PY
}

show_link() {
  [[ -r "$CONFIG_DIR/state.json" ]] || die 'XHTTP is not installed.'
  python3 - "$CONFIG_DIR/state.json" "$MAIN_STATE_FILE" <<'PY'
import json,os,re,shlex,sys,urllib.parse
s=json.load(open(sys.argv[1]))
node_name=s.get('name','')
if not node_name and len(sys.argv)>2 and os.path.isfile(sys.argv[2]):
    try:
        for line in open(sys.argv[2],encoding='utf-8',errors='replace'):
            if line.startswith('NODE_NAME='):
                val=shlex.split(line.split('=',1)[1].strip())[0]
                if re.fullmatch(r'[A-Za-z0-9._-]{1,48}',val):
                    node_name=val
                break
    except OSError:
        pass
node_name=node_name or 'liuis-ray'
q=urllib.parse.urlencode(dict(encryption='none',security='reality',sni=s['sni'],fp='chrome',alpn='h2',pbk=s['public_key'],sid=s['short_id'],type='xhttp',path=s['path'],mode='auto'))
host=s['address']; host='['+host+']' if ':' in host else host
print('Xray '+s['version']+' | TCP '+str(s['port'])+' | XHTTP + REALITY')
print('vless://'+s['uuid']+'@'+host+':'+str(s['port'])+'?'+q+'#'+node_name+'-xhttp')
PY
}

install_service() {
  local port='' port_range='' random=0 latest_core=0 address='' sni='' name='' temp existing=- old_port='' asset
  while (($#)); do
    case "$1" in
      --port) [[ $# -ge 2 ]] || die 'Missing --port value'; validate_port "$2" || die 'Port must be 1-65535'; port="$2"; shift 2 ;;
      --port-range) [[ $# -ge 2 ]] || die 'Missing --port-range value'; validate_port_range "$2" || die 'Port range must be MIN-MAX (1-65535)'; port_range="$2"; shift 2 ;;
      --random-port) random=1; shift ;;
      --latest-core) latest_core=1; shift ;;
      --address) [[ $# -ge 2 ]] || die 'Missing --address value'; address="$2"; shift 2 ;;
      --server-name) [[ $# -ge 2 ]] || die 'Missing --server-name value'; sni="$2"; shift 2 ;;
      --name) [[ $# -ge 2 ]] || die 'Missing --name value'; name="$2"; shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  [[ -z "$port" || ( "$random" == 0 && -z "$port_range" ) ]] || die 'Choose --port, --random-port, or --port-range'
  [[ "$random" == 0 || -z "$port_range" ]] || die 'Choose --random-port or --port-range'
  [[ "$(uname -s)" == Linux && -d /run/systemd/system ]] || die 'Linux with systemd is required.'
  for path in "$CONFIG_DIR" "$BIN_DIR" "$UNIT_FILE" "$CLI_FILE" \
      "$CONFIG_DIR/config.json" "$CONFIG_DIR/state.json" "$BIN_DIR/xray"; do
    [[ ! -L "$path" ]] || die "Refusing redirected path: $path"
  done
  local dep
  for dep in curl python3 unzip openssl; do
    if ! command -v "$dep" >/dev/null; then
      command -v apt-get >/dev/null || die 'Install curl, python3, unzip and openssl first.'
      apt-get update
      apt-get install -y --no-install-recommends ca-certificates curl python3 unzip openssl
      break
    fi
  done
  if [[ -f "$CONFIG_DIR/state.json" ]]; then
    existing="$CONFIG_DIR/state.json"
    old_port="$(python3 - "$existing" <<'PY'
import json,sys
print(json.load(open(sys.argv[1]))['port'])
PY
)"
    validate_port "$old_port" || die 'Invalid saved port'
  elif [[ -e "$BIN_DIR/xray" || -e "$UNIT_FILE" || -e "$CONFIG_DIR/config.json" ]]; then
    die 'Unmanaged XHTTP files found; no files were changed.'
  fi
  if [[ -n "$port_range" ]]; then
    port="$(choose_port "$port_range")"
  elif [[ "$random" == 1 || ( -z "$port" && -z "$old_port" ) ]]; then
    port="$(choose_port 0)"
  elif [[ -z "$port" ]]; then
    port="$old_port"
  fi
  if [[ "$port" != "$old_port" ]]; then
    choose_port "$port" >/dev/null || die "TCP port $port is occupied."
  fi
  if [[ -z "$address" && "$existing" == - ]]; then
    address="$(curl -4fsS --connect-timeout 10 --max-time 20 https://api.ipify.org)"
  fi
  temp="$(mktemp -d)"
  XHTTP_TEMP_DIR="$temp"
  trap 'rm -rf -- "$XHTTP_TEMP_DIR"' EXIT
  case "$(uname -m)" in
    x86_64|amd64) asset=Xray-linux-64.zip ;;
    aarch64|arm64) asset=Xray-linux-arm64-v8a.zip ;;
    *) die 'Only amd64 and arm64 are supported.' ;;
  esac
  if [[ "$latest_core" == 1 ]]; then
    curl -fLsS --retry 3 --connect-timeout 15 --max-time 90 https://api.github.com/repos/XTLS/Xray-core/releases/latest -o "$temp/release.json"
    release_metadata "$temp/release.json" "$asset" >"$temp/release.txt"
  else
    pinned_metadata "$asset" >"$temp/release.txt"
  fi
  local -a release
  mapfile -t release <"$temp/release.txt"
  if [[ "$latest_core" == 0 && -f "$MAIN_XRAY_BIN" && ! -L "$MAIN_XRAY_BIN" && -x "$MAIN_XRAY_BIN" ]] &&
      "$MAIN_XRAY_BIN" version 2>/dev/null | grep -F "Xray ${release[0]#v} " >/dev/null; then
    log "Reusing verified Xray ${release[0]} binary from $MAIN_XRAY_BIN."
    cp -p -- "$MAIN_XRAY_BIN" "$temp/xray"
  else
    log "Downloading official Xray ${release[0]} for the separate XHTTP service."
    curl -fLsS --retry 3 --connect-timeout 15 --max-time 300 "${release[1]}" -o "$temp/xray.zip"
    printf '%s  %s\n' "${release[2]}" "$temp/xray.zip" | sha256sum -c -
    unzip -qo "$temp/xray.zip" xray -d "$temp"
  fi
  chmod 755 "$temp/xray"
  "$temp/xray" version | grep -F "Xray ${release[0]#v} " >/dev/null || die 'Unexpected core version'
  local uuid='' private='' public='' sid=''
  if [[ "$existing" == - ]]; then
    uuid="$("$temp/xray" uuid)"
    "$temp/xray" x25519 >"$temp/keys"
    private="$(awk -F': ' '/^PrivateKey:/ {print $2}' "$temp/keys")"
    public="$(awk -F': ' '/^(Password|PublicKey)( \(PublicKey\))?:/ {print $2; exit}' "$temp/keys")"
    sid="$(openssl rand -hex 8)"
  fi
  render_config "$existing" "$temp/state.json" "$temp/config.json" "$port" "$address" "$sni" "${release[0]}" "$uuid" "$private" "$public" "$sid" "$name"
  "$temp/xray" run -test -config "$temp/config.json"
  cat >"$temp/service" <<EOF
[Unit]
Description=liuis-ray optional VLESS XHTTP REALITY
After=network-online.target
Wants=network-online.target
[Service]
User=$ACCOUNT
Group=$ACCOUNT
ExecStart=$BIN_DIR/xray run -config $CONFIG_DIR/config.json
Restart=on-failure
RestartSec=3
UMask=0077
NoNewPrivileges=true
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
[Install]
WantedBy=multi-user.target
EOF
  local backup was_active=0 was_enabled=0 file key
  backup="$(mktemp -d /var/backups/liuis-ray-xhttp.XXXXXXXX)"
  local -a files=("$BIN_DIR/xray" "$CONFIG_DIR/config.json" "$CONFIG_DIR/state.json" "$UNIT_FILE" "$CLI_FILE")
  local -a keys=(xray config state unit cli)
  for key in "${!files[@]}"; do
    file="${files[$key]}"
    [[ ! -f "$file" ]] || cp -p -- "$file" "$backup/${keys[$key]}"
  done
  systemctl is-active --quiet "$SERVICE" && was_active=1
  systemctl is-enabled --quiet "$SERVICE" && was_enabled=1
  rollback() {
    trap - ERR
    set +e
    systemctl stop "$SERVICE"
    for key in "${!files[@]}"; do
      if [[ -f "$backup/${keys[$key]}" ]]; then cp -p -- "$backup/${keys[$key]}" "${files[$key]}"; else rm -f -- "${files[$key]}"; fi
    done
    [[ "$was_enabled" == 1 ]] || systemctl disable "$SERVICE"
    systemctl daemon-reload
    [[ "$was_active" == 0 ]] || systemctl start "$SERVICE"
    printf '[liuisray-xhttp] Installation failed; optional service restored. Backup: %s\n' "$backup" >&2
    exit 1
  }
  trap rollback ERR
  if ! getent passwd "$ACCOUNT" >/dev/null; then
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$ACCOUNT"
  fi
  install -d -m 750 -o root -g "$ACCOUNT" "$CONFIG_DIR"
  install -d -m 755 -o root -g root "$BIN_DIR"
  systemctl stop "$SERVICE" 2>/dev/null || true
  install -m 755 -o root -g root "$temp/xray" "$BIN_DIR/xray"
  install -m 640 -o root -g "$ACCOUNT" "$temp/config.json" "$CONFIG_DIR/config.json"
  install -m 600 -o root -g root "$temp/state.json" "$CONFIG_DIR/state.json"
  install -m 644 -o root -g root "$temp/service" "$UNIT_FILE"
  if [[ "$SCRIPT_FILE" != "$CLI_FILE" ]]; then
    install -m 755 -o root -g root "$SCRIPT_FILE" "$CLI_FILE"
  fi
  systemctl daemon-reload
  systemctl enable "$SERVICE"
  systemctl restart "$SERVICE"
  local restarts_before restarts_after
  restarts_before="$(systemctl show "$SERVICE" -p NRestarts --value)"
  sleep 3
  systemctl is-active --quiet "$SERVICE"
  restarts_after="$(systemctl show "$SERVICE" -p NRestarts --value)"
  [[ "$restarts_before" == "$restarts_after" ]]
  trap - ERR
  if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw allow "${port}/tcp" || log "Open TCP $port manually in UFW."
    if [[ -n "$old_port" && "$port" != "$old_port" ]]; then
      ufw delete allow "${old_port}/tcp" >/dev/null 2>&1 || log "Remove old UFW rule TCP $old_port manually."
    fi
  fi
  log "Installed independently. Open TCP $port in your cloud firewall. Backup: $backup"
  show_link
}

uninstall_service() {
  [[ "$(uname -s)" == Linux && -d /run/systemd/system ]] || die 'Linux with systemd is required.'
  local path
  for path in "$CONFIG_DIR" "$BIN_DIR" "$UNIT_FILE" "$CLI_FILE" \
      "$CONFIG_DIR/config.json" "$CONFIG_DIR/state.json" "$BIN_DIR/xray"; do
    [[ ! -L "$path" ]] || die "Refusing redirected path: $path"
  done
  if [[ ! -e "$CONFIG_DIR/state.json" && ! -e "$CONFIG_DIR/config.json" && ! -e "$BIN_DIR/xray" && ! -e "$UNIT_FILE" ]]; then
    log 'XHTTP is not installed.'
    return 0
  fi
  local old_port='' backup file key
  if [[ -r "$CONFIG_DIR/state.json" ]]; then
    old_port="$(python3 - "$CONFIG_DIR/state.json" <<'PY' 2>/dev/null || true
import json,sys
print(json.load(open(sys.argv[1]))['port'])
PY
)"
  fi
  backup="$(mktemp -d /var/backups/liuis-ray-xhttp.XXXXXXXX)"
  local -a files=("$BIN_DIR/xray" "$CONFIG_DIR/config.json" "$CONFIG_DIR/state.json" "$UNIT_FILE" "$CLI_FILE")
  local -a keys=(xray config state unit cli)
  for key in "${!files[@]}"; do
    file="${files[$key]}"
    [[ ! -f "$file" ]] || cp -p -- "$file" "$backup/${keys[$key]}"
  done
  systemctl stop "$SERVICE" 2>/dev/null || true
  systemctl disable "$SERVICE" 2>/dev/null || true
  for file in "${files[@]}"; do
    rm -f -- "$file"
  done
  systemctl daemon-reload
  systemctl reset-failed "$SERVICE" 2>/dev/null || true
  rmdir -- "$CONFIG_DIR" "$BIN_DIR" 2>/dev/null || true
  if [[ -n "$old_port" ]] && validate_port "$old_port" && command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    ufw delete allow "${old_port}/tcp" >/dev/null 2>&1 || log "Remove old UFW rule TCP $old_port manually."
  fi
  log "Uninstalled XHTTP service. Recovery backup: $backup"
}

main() {
  [[ "${1:-}" != -h && "${1:-}" != --help && "${1:-}" != help ]] || {
    printf '%s\n' 'Usage: liuisray-xhttp [install [--port PORT | --random-port | --port-range MIN-MAX] [--latest-core] [--address IP_OR_HOST] [--server-name SNI] [--name NAME] | show | status | logs | restart | uninstall]'
    return
  }
  [[ "$(id -u)" == 0 ]] || die 'Run as root.'
  case "${1:-install}" in
    install) [[ $# == 0 ]] || shift; install_service "$@" ;;
    --uninstall) uninstall_service ;;
    --*) install_service "$@" ;;
    show) show_link ;;
    status) systemctl status "$SERVICE" --no-pager ;;
    logs) journalctl -u "$SERVICE" -n 80 --no-pager ;;
    restart) "$BIN_DIR/xray" run -test -config "$CONFIG_DIR/config.json"; systemctl restart "$SERVICE" ;;
    uninstall) uninstall_service ;;
    *) die 'Unknown command; use --help.' ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
