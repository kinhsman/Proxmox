#!/bin/bash
# LXC browser: a full Chromium you open from any other browser, with a token login.
# The login is a normal web page (nginx + a small Python check), not the browser's own popup:
# paste the token, or open the login link. Chromium itself listens only on this box's loopback.
#
# Run it in the Proxmox host shell: it makes a new Debian LXC, sets it all up inside, and prints
# the URL and token. Run it inside an existing Debian LXC or box: it sets up that box.
# Every shell login shows the URL and token again. In an LXC it made, the Proxmox Console logs
# in as root by itself, and its Notes show the URL and token.
#
#   Install:    bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh)"
#   Options:    BROWSER_TOKEN=my-long-secret BROWSER_DNS=10.0.0.1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh)"
#   Remove:     on Proxmox: pct stop <CTID> && pct destroy <CTID>
#               inside a box: bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh)" -- uninstall
#
# Options (all optional):
#   BROWSER_TOKEN    login token           (default: random; a re-run keeps the saved one)
#   BROWSER_DNS      DNS server to use     (default: whatever the box uses)
#   BROWSER_TZ       time zone             (default: this box's)
#   BROWSER_PORT     HTTPS port            (default: 3001)
#   BROWSER_WIDEVINE 0 skips Widevine, the DRM piece Netflix, Disney+ and Spotify need (default: 1)
#   BROWSER_GPU      0 leaves the graphics card alone (default: 1, use an Intel or AMD card if found)
# Proxmox host only:
#   BROWSER_CTID     container ID          (default: next free)
#   BROWSER_HOSTNAME container name        (default: lxc-browser)
#   BROWSER_BRIDGE   network bridge        (default: vmbr0)
#   BROWSER_STORAGE  disk storage          (default: local-lvm, else the first that holds containers)
#
# An existing LXC needs nesting on. On the Proxmox host:
#   pct set <CTID> --features nesting=1,keyctl=1 && pct reboot <CTID>
# To give an existing LXC the graphics card too (then run the script inside it again):
#   pct set <CTID> --dev0 /dev/dri/renderD128,mode=0666 && pct reboot <CTID>
set -euo pipefail

SCRIPT_URL=https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/lxc-browser.sh
NAME=lxc-browser
INFO=/root/browser-login.txt
IMAGE=lscr.io/linuxserver/chromium:latest
WATCHDOG=/usr/local/bin/browser-watchdog.sh
UNIT=/etc/systemd/system/browser-watchdog.service
WELCOME=/etc/profile.d/lxc-browser.sh
AUTOLOGIN=/etc/systemd/system/container-getty@1.service.d/autologin.conf
DATA=/opt/lxc-browser
WIDEVINE=$DATA/WidevineCdm
POLICIES=$DATA/policies
GATE=$DATA/login-gate.py
GATE_ENV=$DATA/login-gate.env
GATE_UNIT=/etc/systemd/system/browser-login.service
NGINX_CONF=/etc/nginx/conf.d/lxc-browser.conf
TLS=$DATA/tls
CHROME_DEB=https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb

# Each step shows a spinning dot with its message; the next step (or the end) turns it into a
# green tick. Without a terminal (a pipe, a log) it prints plain "==>" lines instead.
SPIN_PID=""; SPIN_MSG=""
spin_run() {
  SPIN_MSG=$1
  if [ -t 1 ]; then
    printf '\033[?25l'
    ( while :; do
        for f in ⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏; do printf '\r\033[K\033[1;36m%s\033[0m %s' "$f" "$1"; sleep 0.1; done
      done ) &
    SPIN_PID=$!
  else
    printf '\033[1;36m==>\033[0m %s\n' "$1"
  fi
}
# spin_end ok|fail|quiet: stop the spinner; ok and fail leave a tick or a cross behind.
spin_end() {
  if [ -n "$SPIN_PID" ]; then
    { kill "$SPIN_PID"; wait "$SPIN_PID"; } 2>/dev/null || true
    SPIN_PID=""
    printf '\r\033[K\033[?25h'
    case "${1:-ok}" in
      ok)   printf '\033[1;32m✔\033[0m %s\n' "$SPIN_MSG" ;;
      fail) printf '\033[1;31m✘\033[0m %s\n' "$SPIN_MSG" ;;
    esac
  fi
  SPIN_MSG=""
}
say()  { spin_end ok; spin_run "$*"; }
die()  { spin_end fail; printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }
trap 'rc=$?; [ "$rc" -ne 0 ] && spin_end fail || spin_end ok; exit $rc' EXIT
trap 'exit 130' INT TERM

[ "$(id -u)" = 0 ] || die "run as root"

# The first Intel or AMD graphics card's render node, or nothing. With it the card draws the
# screen and makes the video, so it is much smoother and lighter on the CPU. Other cards (Nvidia,
# a VM's virtual one) need drivers this setup does not have, so they are left alone.
find_gpu() {
  [ "${BROWSER_GPU:-1}" != 0 ] || return 0
  local n drv
  for n in /dev/dri/renderD*; do
    [ -c "$n" ] || continue
    drv=$(basename "$(readlink -f "/sys/class/drm/${n##*/}/device/driver" 2>/dev/null)" 2>/dev/null || true)
    case "$drv" in i915|xe|amdgpu) echo "$n"; return 0 ;; esac
  done
}

# ---------------------------------------------------------------------------------------------
# On a Proxmox host: make the LXC, then run this same script inside it.
# ---------------------------------------------------------------------------------------------
if command -v pct >/dev/null && [ -d /etc/pve ]; then
  [ "${1:-}" = uninstall ] && die "on Proxmox, remove the container instead: pct stop <CTID> && pct destroy <CTID>"
  CTID=${BROWSER_CTID:-$(pvesh get /cluster/nextid)}
  HOST=${BROWSER_HOSTNAME:-lxc-browser}
  BRIDGE=${BROWSER_BRIDGE:-vmbr0}
  pct status "$CTID" >/dev/null 2>&1 && die "container $CTID already exists; pick another with BROWSER_CTID=<id>"

  STORE=${BROWSER_STORAGE:-}
  if [ -z "$STORE" ]; then
    ROOTDIRS=$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}')
    STORE=$(echo "$ROOTDIRS" | grep -x local-lvm || echo "$ROOTDIRS" | head -1)
  fi
  [ -n "$STORE" ] || die "no storage can hold containers; set BROWSER_STORAGE=<name>"

  # Newest Debian 12 or 13 template already here, else download Debian 12.
  TMPL=$(for s in $(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}'); do
           pveam list "$s" 2>/dev/null | awk 'NR>1{print $1}'; done | grep -E 'debian-1[23]-standard_' | sort -t_ -k2 -V | tail -1)
  if [ -z "$TMPL" ]; then
    TSTORE=$(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $3=="active"{print $1}' | head -1)
    [ -n "$TSTORE" ] || die "no storage can hold templates"
    say "Downloading the Debian 12 template"
    pveam update >/dev/null 2>&1
    T=$(pveam available --section system | awk '{print $2}' | grep -E '^debian-12-standard_' | sort -V | tail -1)
    [ -n "$T" ] || die "could not find a Debian 12 template to download"
    pveam download "$TSTORE" "$T" >/dev/null 2>&1
    TMPL="$TSTORE:vztmpl/$T"
  fi

  say "Making LXC $CTID ($HOST) on $STORE from ${TMPL##*/}"
  pct create "$CTID" "$TMPL" --hostname "$HOST" --cores 2 --memory 4096 --swap 512 \
    --rootfs "$STORE:10" --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" \
    --unprivileged 1 --features nesting=1,keyctl=1 --onboot 0 \
    --description "LXC browser. Remove: pct stop $CTID && pct destroy $CTID" >/dev/null
  # Share the host's graphics card. An older Proxmox that can not do this carries on without it.
  GPU=$(find_gpu)
  [ -z "$GPU" ] || pct set "$CTID" --dev0 "$GPU,mode=0666" >/dev/null 2>&1 || true
  pct start "$CTID"

  # A first boot can take minutes on a busy or slow disk, so wait up to 15 and say so.
  say "Waiting for the network (a first boot can take a few minutes on a busy disk)"
  START=$SECONDS; NEXT=60
  until pct exec "$CTID" -- getent hosts deb.debian.org >/dev/null 2>&1; do
    WAITED=$((SECONDS - START))
    [ "$WAITED" -ge 900 ] && die "LXC $CTID has no internet after 15 minutes (DHCP on $BRIDGE?). Remove it: pct stop $CTID && pct destroy $CTID"
    if [ "$WAITED" -ge "$NEXT" ]; then spin_end quiet; spin_run "Waiting for the network (still going, $((WAITED / 60)) min)"; NEXT=$((NEXT + 60)); fi
    sleep 5
  done

  # Hand this very script to the container: the file when run as one, else the text bash -c got.
  TMP=$(mktemp)
  if [ -f "$0" ] && grep -q 'LXC browser' "$0" 2>/dev/null; then cp "$0" "$TMP"
  elif [ -n "${BASH_EXECUTION_STRING:-}" ]; then printf '%s\n' "$BASH_EXECUTION_STRING" > "$TMP"
  else curl -fsSL "$SCRIPT_URL" -o "$TMP"; fi
  pct push "$CTID" "$TMP" /root/lxc-browser.sh --perms 755
  rm -f "$TMP"

  TZ_HOST=${BROWSER_TZ:-$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}
  spin_end ok
  pct exec "$CTID" -- env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root LANG=C.UTF-8 TERM=xterm \
    BROWSER_TOKEN="${BROWSER_TOKEN:-}" BROWSER_DNS="${BROWSER_DNS:-}" \
    BROWSER_TZ="$TZ_HOST" BROWSER_PORT="${BROWSER_PORT:-}" BROWSER_WIDEVINE="${BROWSER_WIDEVINE:-}" BROWSER_GPU="${BROWSER_GPU:-}" BROWSER_IN_LXC="$CTID" \
    bash /root/lxc-browser.sh

  # The LXC's Notes (its Summary page) show the URL and login too.
  LOGIN=$(pct exec "$CTID" -- cat "$INFO" 2>/dev/null || true)
  L_URL=$(printf '%s\n' "$LOGIN" | sed -n 's/^URL: *//p')
  L_TOKEN=$(printf '%s\n' "$LOGIN" | sed -n 's/^Token: *//p')
  [ -n "$L_URL" ] && pct set "$CTID" --description "$(printf 'URL: <a href="%s" target="_blank">%s</a>\n\nToken: `%s`\n\nLogin link: <a href="%slb-login?token=%s" target="_blank">open</a>\n\nRemove: `pct stop %s && pct destroy %s`\n' \
    "$L_URL" "$L_URL" "$L_TOKEN" "$L_URL" "$L_TOKEN" "$CTID" "$CTID")"
  exit 0
fi

if [ "${1:-}" = uninstall ]; then
  say "Removing the LXC browser"
  systemctl disable --now browser-watchdog browser-login 2>/dev/null || true
  rm -f "$WATCHDOG" "$UNIT" "$GATE_UNIT" "$WELCOME" "$NGINX_CONF"; systemctl daemon-reload 2>/dev/null || true
  systemctl reload nginx 2>/dev/null || true
  if command -v docker >/dev/null; then
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker volume rm "$NAME-config" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
  fi
  rm -f "$INFO"; rm -rf "$DATA"
  say "Done. Docker and nginx are left installed (apt purge docker.io nginx-light to remove them)."
  exit 0
fi

grep -qiE 'debian|ubuntu' /etc/os-release || die "this script is for Debian or Ubuntu"

# 1. Docker
if ! command -v docker >/dev/null; then
  say "Installing Docker (a few minutes)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq docker.io curl openssl ca-certificates >/dev/null
fi
command -v curl >/dev/null || { apt-get update -qq; apt-get install -y -qq curl >/dev/null; }
systemctl enable --now docker >/dev/null 2>&1 || true
if ! docker info >/dev/null 2>&1; then
  die "Docker will not start. In a Proxmox LXC, turn nesting on from the Proxmox host:
  pct set <CTID> --features nesting=1,keyctl=1 && pct reboot <CTID>
then run this again."
fi

# Boxes made before the rename used the old name: move their data and login over, drop the old bits.
OLD=throwaway-browser
if [ -d "/opt/$OLD" ] && [ ! -d "$DATA" ]; then
  say "Moving this box over to the new name"
  mv "/opt/$OLD" "$DATA"
  if docker volume inspect "$OLD-config" >/dev/null 2>&1; then
    docker rm -f "$OLD" >/dev/null 2>&1 || true
    docker volume create "$NAME-config" >/dev/null
    docker run --rm --entrypoint cp -v "$OLD-config":/from -v "$NAME-config":/to "$IMAGE" -a /from/. /to/ >/dev/null 2>&1 \
      && docker volume rm "$OLD-config" >/dev/null 2>&1 || true
  fi
  rm -f "/etc/nginx/conf.d/$OLD.conf" "/etc/profile.d/$OLD.sh"
fi

# Login page: nginx serves the browser over https and shows a normal web login form (so a
# password manager can fill it); a tiny Python service checks the password.
if ! command -v nginx >/dev/null || ! command -v python3 >/dev/null || ! command -v openssl >/dev/null; then
  say "Installing nginx and python3"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq nginx-light python3-minimal openssl >/dev/null
fi

# 2. Login token (a re-run keeps the saved one unless a new one is given)
TOKEN=${BROWSER_TOKEN:-}
if [ -f "$INFO" ] && [ -z "$TOKEN" ]; then TOKEN=$(sed -n 's/^Token: *//p' "$INFO"); fi
TOKEN=${TOKEN:-$(openssl rand -hex 16)}
case "$TOKEN" in *[!A-Za-z0-9._~-]*) die "BROWSER_TOKEN may only use letters, digits and . _ ~ -";; esac
PORT=${BROWSER_PORT:-3001}; [ -n "$PORT" ] || PORT=3001
TZ_NAME=${BROWSER_TZ:-$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}
case "$PORT" in 3000|3002) die "BROWSER_PORT can not be $PORT (used inside this box)";; esac
DNS_ARGS=()
[ -n "${BROWSER_DNS:-}" ] && DNS_ARGS=(--dns "$BROWSER_DNS")

# 3. The browser
say "Downloading the browser (about 1.5 GB the first time)"
docker pull -q "$IMAGE" >/dev/null

# Widevine: Chromium ships without it, so Netflix stops with M7701-1003 and other streaming sites
# will not play. Taken from Google's own Chrome package and kept on this box, then handed to the
# container read-only, so it survives the container being remade. Every run fetches the current one;
# if that fails, the one already here stays, and with none the browser still works, minus DRM video.
WV_ARGS=()
if [ "${BROWSER_WIDEVINE:-1}" != 0 ]; then
  if [ "$(dpkg --print-architecture 2>/dev/null)" != amd64 ]; then
    say "Skipping Widevine: Google only makes it for 64-bit Intel/AMD Linux"
  else
    say "Getting Widevine from Google Chrome (about 120 MB)"
    # On disk, not /tmp: Debian 13 keeps /tmp in memory, and unpacking Chrome there can use up the
    # box's RAM and take the running browser down with it.
    WT=$(mktemp -d -p /var/tmp)
    if curl -fsSL "$CHROME_DEB" -o "$WT/chrome.deb" && dpkg-deb -x "$WT/chrome.deb" "$WT/x" \
       && [ -f "$WT/x/opt/google/chrome/WidevineCdm/manifest.json" ]; then
      mkdir -p "$DATA"; rm -rf "$WIDEVINE"
      cp -a "$WT/x/opt/google/chrome/WidevineCdm" "$WIDEVINE"
    elif [ -d "$WIDEVINE" ]; then
      say "Could not download Widevine; keeping the one already here"
    else
      say "Could not download Widevine; streaming sites will not play video"
    fi
    rm -rf "$WT"
  fi
  [ -f "$WIDEVINE/manifest.json" ] && WV_ARGS=(-v "$WIDEVINE":/usr/lib/chromium/WidevineCdm:ro)
fi

# Stay signed in like a regular PC. Chromium here is often stopped hard (the watchdog, a restart),
# and a fresh start throws away every session cookie, which is how most sites keep you signed in.
# "Continue where you left off" keeps them on disk and brings the tabs back.
mkdir -p "$POLICIES"
cat > "$POLICIES/lxc-browser.json" <<'EOF'
{ "RestoreOnStartup": 1 }
EOF

GPU_ARGS=()
GRAPHICS="no usable card, drawn by the CPU"
GPU=$(find_gpu)
if [ -n "$GPU" ]; then
  GPU_ARGS=(--device "$GPU" -e DRINODE="$GPU" -e DRI_NODE="$GPU")
  GRAPHICS="using the graphics card ($GPU)"
fi

docker stop -t 15 "$NAME" >/dev/null 2>&1 || true
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" \
  --restart unless-stopped \
  --security-opt seccomp=unconfined \
  --shm-size 1g \
  "${DNS_ARGS[@]}" \
  "${GPU_ARGS[@]}" \
  -e TZ="$TZ_NAME" -e PUID=1000 -e PGID=1000 \
  -e TITLE="LXC browser" \
  -e CHROME_CLI="--hide-crash-restore-bubble" \
  -p 127.0.0.1:3000:3000 \
  -v "$NAME-config":/config \
  "${WV_ARGS[@]}" \
  -v "$POLICIES":/etc/chromium/policies/managed:ro \
  "$IMAGE" >/dev/null

# 3b. Login gate: the browser itself has no password now and is only reachable from this box.
#     nginx (https, the port people open) sends anyone without the login cookie to a login form.
mkdir -p "$DATA" "$TLS"
[ -f "$DATA/secret" ] || ( umask 077; openssl rand -hex 32 > "$DATA/secret" )
( umask 077; printf 'GATE_TOKEN=%s\n' "$TOKEN" > "$GATE_ENV" )
[ -f "$TLS/cert.pem" ] || openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$NAME" \
  -keyout "$TLS/key.pem" -out "$TLS/cert.pem" >/dev/null 2>&1

cat > "$GATE" <<'PYEOF'
#!/usr/bin/env python3
# Token login for the LXC browser. nginx asks /check on every request; a good token sets a cookie.
# The token can be typed into the form or sent as /lb-login?token=... (the login link).
import hashlib, hmac, html, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

D = os.path.dirname(os.path.abspath(__file__))
SECRET = open(os.path.join(D, "secret"), "rb").read().strip()
ENV = dict(l.rstrip("\n").split("=", 1) for l in open(os.path.join(D, "login-gate.env")) if "=" in l)
LOGIN_TOKEN = ENV["GATE_TOKEN"]
COOKIE, MAXAGE = "lb_login", 30 * 86400
CK = hmac.new(SECRET, ("login:" + LOGIN_TOKEN).encode(), hashlib.sha256).hexdigest()
FAILS = {}

PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>LXC browser</title><style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#14161a;color:#e8e8e8;font:16px system-ui,sans-serif}
form{background:#1e2127;padding:28px;border-radius:10px;width:320px;box-shadow:0 4px 24px #0006}
h1{font-size:20px;margin:0 0 18px}label{display:block;font-size:13px;margin:12px 0 4px;color:#aab}
input{box-sizing:border-box;width:100%%;padding:10px;border:1px solid #3a3f4a;border-radius:6px;background:#14161a;color:#fff;font-size:16px}
button{margin-top:18px;width:100%%;padding:11px;border:0;border-radius:6px;background:#2d8cff;color:#fff;font-size:16px;cursor:pointer}
.e{color:#ff7b7b;font-size:14px;margin-top:12px}</style></head><body>
<form method="post" action="/lb-login" autocomplete="on"><h1>LXC browser</h1>
<label for="token">Token</label><input id="token" name="token" type="password" autocomplete="current-password" autocapitalize="off" autofocus required>
%s<button type="submit">Sign in</button></form></body></html>"""


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _send(self, code, body=b"", headers=()):
        self.send_response(code)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _cookie_ok(self):
        for part in self.headers.get("Cookie", "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == COOKIE and hmac.compare_digest(v, CK):
                return True
        return False

    def _form(self, err=""):
        msg = '<div class="e">%s</div>' % html.escape(err) if err else ""
        self._send(200, (PAGE % msg).encode(),
                   [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "no-store")])

    def _try(self, tok):
        """Check a token; on success send the cookie and go to the browser, else show the form."""
        ip = self.headers.get("X-Real-IP", "")
        fails = [t for t in FAILS.get(ip, []) if time.time() - t < 300]
        if len(fails) >= 5:
            return self._form("Too many tries. Wait a few minutes.")
        if not hmac.compare_digest(tok.encode(), LOGIN_TOKEN.encode()):
            FAILS[ip] = fails + [time.time()]
            time.sleep(1)
            return self._form("Wrong token.")
        FAILS.pop(ip, None)
        self._send(303, headers=[("Location", "/"), ("Cache-Control", "no-store"), ("Set-Cookie",
                   "%s=%s; Max-Age=%d; Path=/; HttpOnly; Secure; SameSite=Lax" % (COOKIE, CK, MAXAGE))])

    def do_GET(self):
        u = urlsplit(self.path)
        if u.path == "/check":
            return self._send(204 if self._cookie_ok() else 401)
        if self._cookie_ok():
            return self._send(303, headers=[("Location", "/")])
        tok = parse_qs(u.query).get("token", [""])[0]
        if tok:
            return self._try(tok)
        self._form()

    def do_POST(self):
        n = min(int(self.headers.get("Content-Length") or 0), 4096)
        f = parse_qs(self.rfile.read(n).decode(errors="replace"))
        self._try(f.get("token", [""])[0].strip())


ThreadingHTTPServer(("127.0.0.1", 3002), H).serve_forever()
PYEOF
chmod 755 "$GATE"

cat > "$GATE_UNIT" <<EOF
[Unit]
Description=Login page for the LXC browser
After=network.target
[Service]
ExecStart=/usr/bin/python3 $GATE
Restart=always
[Install]
WantedBy=multi-user.target
EOF

cat > "$NGINX_CONF" <<EOF
map \$http_upgrade \$lb_conn { default upgrade; '' close; }
server {
  listen $PORT ssl;
  listen [::]:$PORT ssl;
  ssl_certificate $TLS/cert.pem;
  ssl_certificate_key $TLS/key.pem;
  client_max_body_size 0;

  location = /lb-login {
    proxy_pass http://127.0.0.1:3002/;
    proxy_set_header X-Real-IP \$remote_addr;
  }
  location = /lb-check {
    internal;
    proxy_pass http://127.0.0.1:3002/check;
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_set_header Cookie \$http_cookie;
  }
  location / {
    auth_request /lb-check;
    error_page 401 = @lb_login;
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$lb_conn;
    proxy_set_header Host \$host;
    proxy_buffering off;
    proxy_read_timeout 86400;
  }
  location @lb_login { return 302 /lb-login; }
}
EOF
rm -f /etc/nginx/sites-enabled/default
nginx -t >/dev/null 2>&1 || die "nginx rejected its config; see: nginx -t"
systemctl daemon-reload
systemctl enable --now nginx >/dev/null 2>&1 || true
systemctl enable browser-login >/dev/null 2>&1
systemctl restart browser-login
systemctl reload nginx 2>/dev/null || systemctl restart nginx

# 4. Watchdog: closing the last tab quits Chromium and the screen goes black, so reopen it.
#    The image has no window manager process to watch, so look for Chromium itself and start it
#    on the screen's Wayland socket once selkies is ready.
cat > "$WATCHDOG" <<EOF
#!/bin/sh
C=$NAME
MISS=0
while true; do
  sleep 2
  docker ps -q -f name=^\$C\$ | grep -q . || { MISS=0; continue; }
  docker exec \$C pgrep -f /usr/lib/chromium/chromium >/dev/null && { MISS=0; continue; }
  # the screen is ready once selkies is up and has made its Wayland socket
  docker exec \$C sh -c 'test -S /config/.XDG/wayland-0 && pgrep -x selkies >/dev/null' || { MISS=0; continue; }
  MISS=\$((MISS + 1))
  [ \$MISS -ge 3 ] || continue
  MISS=0
  docker exec -d -u abc -e HOME=/config -e DISPLAY=:0 -e PIXELFLUX_WAYLAND=true \\
    -e WAYLAND_DISPLAY=wayland-0 -e XDG_RUNTIME_DIR=/config/.XDG \\
    -e DBUS_SESSION_BUS_ADDRESS=unix:path=/config/.XDG/bus \$C wrapped-chromium --hide-crash-restore-bubble
  logger -t $NAME "reopened chromium"
  sleep 5
done
EOF
chmod 755 "$WATCHDOG"
cat > "$UNIT" <<EOF
[Unit]
Description=Reopen Chromium in the LXC browser
After=docker.service
[Service]
ExecStart=$WATCHDOG
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now browser-watchdog >/dev/null 2>&1
systemctl restart browser-watchdog

# 5. Wait until the page answers
say "Starting up"
code=000; page=000
for _ in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3000/" || true)
  page=$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:$PORT/lb-login" || true)
  [ "$code" = 200 ] && [ "$page" = 200 ] && break
  sleep 2
done
[ "$code" = 200 ] || die "the browser did not come up; see: docker logs $NAME"
[ "$page" = 200 ] || die "the login page did not come up; see: systemctl status browser-login nginx"

# 6. Welcome screen: every login shell shows the URL and token (read fresh, so a new IP shows).
cat > "$WELCOME" <<EOF
# LXC browser login, shown at every shell login. Added by lxc-browser.sh.
case \$- in *i*) ;; *) return 0 2>/dev/null || exit 0 ;; esac
[ -r $INFO ] || return 0 2>/dev/null || exit 0
_lb_ip=\$(hostname -I 2>/dev/null | awk '{print \$1}')
_lb_token=\$(sed -n 's/^Token: *//p' $INFO)
_lb_state=\$(docker inspect -f '{{.State.Status}}' $NAME 2>/dev/null || echo "not found")
printf '\n  \033[1;36mLXC browser\033[0m (%s)\n' "\$_lb_state"
printf '  \033[33mURL:\033[0m       \033[1;32mhttps://%s:$PORT/\033[0m\n' "\${_lb_ip:-<this-box-ip>}"
printf '  \033[33mToken:\033[0m     \033[1;32m%s\033[0m\n' "\$_lb_token"
printf '  \033[33mLogin link:\033[0m \033[1;32mhttps://%s:$PORT/lb-login?token=%s\033[0m\n\n' "\${_lb_ip:-<this-box-ip>}" "\$_lb_token"
unset _lb_ip _lb_token _lb_state
EOF
chmod 644 "$WELCOME"

# 7. In an LXC this script made, the Proxmox Console logs in as root by itself.
if [ -n "${BROWSER_IN_LXC:-}" ]; then
  mkdir -p "$(dirname "$AUTOLOGIN")"
  cat > "$AUTOLOGIN" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear --keep-baud tty%I 115200,38400,9600 $TERM
EOF
  systemctl daemon-reload
  systemctl restart container-getty@1.service 2>/dev/null || true
fi

IP=$(hostname -I 2>/dev/null | awk '{print $1}')
URL="https://${IP:-<this-box-ip>}:$PORT/"
if [ -n "${BROWSER_IN_LXC:-}" ]; then
  REMOVE="on the Proxmox host: pct stop $BROWSER_IN_LXC && pct destroy $BROWSER_IN_LXC"
else
  REMOVE="bash -c \"\$(curl -fsSL $SCRIPT_URL)\" -- uninstall"
fi
umask 077
printf 'URL: %s\nToken: %s\n' "$URL" "$TOKEN" > "$INFO"

spin_end ok
cat <<EOF

  LXC browser is ready

  URL:         $URL
  Token:       $TOKEN
  Login link:  ${URL}lb-login?token=$TOKEN
  Graphics:    $GRAPHICS

  Your browser will warn about the certificate the first time: click Advanced, then Proceed.
  Saved to $INFO
  Remove it: $REMOVE

EOF
