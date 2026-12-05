#!/bin/bash
# Throwaway browser: a full Chromium you open from any other browser, with a login.
# The login is a normal web form (nginx + a small Python check), not the browser's own popup,
# so a password manager can fill it. Chromium itself listens only on this box's loopback.
#
# Run it in the Proxmox host shell: it makes a new Debian LXC, sets it all up inside, and prints
# the URL, user and password. Run it inside an existing Debian LXC or box: it sets up that box.
# Every shell login shows the URL and login again. In an LXC it made, the Proxmox Console logs
# in as root by itself, and its Notes show the URL and login.
#
#   Install:    bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/throwaway-browser.sh)"
#   Options:    BROWSER_USER=me BROWSER_PASS=secret BROWSER_DNS=10.0.0.1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/throwaway-browser.sh)"
#   Remove:     on Proxmox: pct stop <CTID> && pct destroy <CTID>
#               inside a box: bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/throwaway-browser.sh)" -- uninstall
#
# Options (all optional):
#   BROWSER_USER     login name            (default: user)
#   BROWSER_PASS     login password        (default: random; a re-run keeps the saved one)
#   BROWSER_DNS      DNS server to use     (default: whatever the box uses)
#   BROWSER_TZ       time zone             (default: this box's)
#   BROWSER_PORT     HTTPS port            (default: 3001)
#   BROWSER_WIDEVINE 0 skips Widevine, the DRM piece Netflix, Disney+ and Spotify need (default: 1)
# Proxmox host only:
#   BROWSER_CTID     container ID          (default: next free)
#   BROWSER_HOSTNAME container name        (default: throwaway-browser)
#   BROWSER_BRIDGE   network bridge        (default: vmbr0)
#   BROWSER_STORAGE  disk storage          (default: local-lvm, else the first that holds containers)
#
# An existing LXC needs nesting on. On the Proxmox host:
#   pct set <CTID> --features nesting=1,keyctl=1 && pct reboot <CTID>
set -euo pipefail

SCRIPT_URL=https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/throwaway-browser.sh
NAME=throwaway-browser
INFO=/root/browser-login.txt
IMAGE=lscr.io/linuxserver/chromium:latest
WATCHDOG=/usr/local/bin/browser-watchdog.sh
UNIT=/etc/systemd/system/browser-watchdog.service
WELCOME=/etc/profile.d/throwaway-browser.sh
AUTOLOGIN=/etc/systemd/system/container-getty@1.service.d/autologin.conf
DATA=/opt/throwaway-browser
WIDEVINE=$DATA/WidevineCdm
POLICIES=$DATA/policies
GATE=$DATA/login-gate.py
GATE_ENV=$DATA/login-gate.env
GATE_UNIT=/etc/systemd/system/browser-login.service
NGINX_CONF=/etc/nginx/conf.d/throwaway-browser.conf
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

# ---------------------------------------------------------------------------------------------
# On a Proxmox host: make the LXC, then run this same script inside it.
# ---------------------------------------------------------------------------------------------
if command -v pct >/dev/null && [ -d /etc/pve ]; then
  [ "${1:-}" = uninstall ] && die "on Proxmox, remove the container instead: pct stop <CTID> && pct destroy <CTID>"
  CTID=${BROWSER_CTID:-$(pvesh get /cluster/nextid)}
  HOST=${BROWSER_HOSTNAME:-throwaway-browser}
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
  pct create "$CTID" "$TMPL" --hostname "$HOST" --cores 2 --memory 2048 --swap 512 \
    --rootfs "$STORE:10" --net0 "name=eth0,bridge=$BRIDGE,ip=dhcp" \
    --unprivileged 1 --features nesting=1,keyctl=1 --onboot 0 \
    --description "Throwaway browser. Remove: pct stop $CTID && pct destroy $CTID" >/dev/null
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
  if [ -f "$0" ] && grep -q 'Throwaway browser' "$0" 2>/dev/null; then cp "$0" "$TMP"
  elif [ -n "${BASH_EXECUTION_STRING:-}" ]; then printf '%s\n' "$BASH_EXECUTION_STRING" > "$TMP"
  else curl -fsSL "$SCRIPT_URL" -o "$TMP"; fi
  pct push "$CTID" "$TMP" /root/throwaway-browser.sh --perms 755
  rm -f "$TMP"

  TZ_HOST=${BROWSER_TZ:-$(cat /etc/timezone 2>/dev/null || timedatectl show -p Timezone --value 2>/dev/null || echo UTC)}
  spin_end ok
  pct exec "$CTID" -- env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root LANG=C.UTF-8 TERM=xterm \
    BROWSER_USER="${BROWSER_USER:-}" BROWSER_PASS="${BROWSER_PASS:-}" BROWSER_DNS="${BROWSER_DNS:-}" \
    BROWSER_TZ="$TZ_HOST" BROWSER_PORT="${BROWSER_PORT:-}" BROWSER_WIDEVINE="${BROWSER_WIDEVINE:-}" BROWSER_IN_LXC="$CTID" \
    bash /root/throwaway-browser.sh

  # The LXC's Notes (its Summary page) show the URL and login too.
  LOGIN=$(pct exec "$CTID" -- cat "$INFO" 2>/dev/null || true)
  L_URL=$(printf '%s\n' "$LOGIN" | sed -n 's/^URL: *//p')
  L_USER=$(printf '%s\n' "$LOGIN" | sed -n 's/^User: *//p')
  L_PASS=$(printf '%s\n' "$LOGIN" | sed -n 's/^Password: *//p')
  [ -n "$L_URL" ] && pct set "$CTID" --description "$(printf 'URL: [%s](%s)\n\nUser: `%s`\n\nPassword: `%s`\n\nRemove: `pct stop %s && pct destroy %s`\n' \
    "$L_URL" "$L_URL" "$L_USER" "$L_PASS" "$CTID" "$CTID")"
  exit 0
fi

if [ "${1:-}" = uninstall ]; then
  say "Removing the throwaway browser"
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

# Login page: nginx serves the browser over https and shows a normal web login form (so a
# password manager can fill it); a tiny Python service checks the password.
if ! command -v nginx >/dev/null || ! command -v python3 >/dev/null || ! command -v openssl >/dev/null; then
  say "Installing nginx and python3"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq nginx-light python3-minimal openssl >/dev/null
fi

# 2. Login (a re-run keeps the saved password unless a new one is given)
USER_NAME=${BROWSER_USER:-}
PASS=${BROWSER_PASS:-}
if [ -f "$INFO" ]; then
  [ -n "$USER_NAME" ] || USER_NAME=$(sed -n 's/^User: *//p' "$INFO")
  [ -n "$PASS" ] || PASS=$(sed -n 's/^Password: *//p' "$INFO")
fi
USER_NAME=${USER_NAME:-user}
PASS=${PASS:-$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 14)}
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
    WT=$(mktemp -d)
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
cat > "$POLICIES/throwaway-browser.json" <<'EOF'
{ "RestoreOnStartup": 1 }
EOF

docker stop -t 15 "$NAME" >/dev/null 2>&1 || true
docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" \
  --restart unless-stopped \
  --security-opt seccomp=unconfined \
  --shm-size 1g \
  "${DNS_ARGS[@]}" \
  -e TZ="$TZ_NAME" -e PUID=1000 -e PGID=1000 \
  -e TITLE="Throwaway browser" \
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
( umask 077; printf 'GATE_USER=%s\nGATE_PASS=%s\n' "$USER_NAME" "$PASS" > "$GATE_ENV" )
[ -f "$TLS/cert.pem" ] || openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$NAME" \
  -keyout "$TLS/key.pem" -out "$TLS/cert.pem" >/dev/null 2>&1

cat > "$GATE" <<'PYEOF'
#!/usr/bin/env python3
# Login form for the throwaway browser. nginx asks /check on every request; a good login sets a cookie.
import hashlib, hmac, html, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

D = os.path.dirname(os.path.abspath(__file__))
SECRET = open(os.path.join(D, "secret"), "rb").read().strip()
ENV = dict(l.rstrip("\n").split("=", 1) for l in open(os.path.join(D, "login-gate.env")) if "=" in l)
USER, PASS = ENV["GATE_USER"], ENV["GATE_PASS"]
COOKIE, MAXAGE = "tb_login", 30 * 86400
TOKEN = hmac.new(SECRET, ("login:" + USER + ":" + PASS).encode(), hashlib.sha256).hexdigest()
FAILS = {}

PAGE = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Throwaway browser</title><style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#14161a;color:#e8e8e8;font:16px system-ui,sans-serif}
form{background:#1e2127;padding:28px;border-radius:10px;width:300px;box-shadow:0 4px 24px #0006}
h1{font-size:20px;margin:0 0 18px}label{display:block;font-size:13px;margin:12px 0 4px;color:#aab}
input{box-sizing:border-box;width:100%%;padding:10px;border:1px solid #3a3f4a;border-radius:6px;background:#14161a;color:#fff;font-size:16px}
button{margin-top:18px;width:100%%;padding:11px;border:0;border-radius:6px;background:#2d8cff;color:#fff;font-size:16px;cursor:pointer}
.e{color:#ff7b7b;font-size:14px;margin-top:12px}</style></head><body>
<form method="post" action="/tb-login" autocomplete="on"><h1>Throwaway browser</h1>
<label for="username">User</label><input id="username" name="username" type="text" autocomplete="username" autocapitalize="off" autofocus required>
<label for="password">Password</label><input id="password" name="password" type="password" autocomplete="current-password" required>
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
            if k == COOKIE and hmac.compare_digest(v, TOKEN):
                return True
        return False

    def _form(self, err=""):
        msg = '<div class="e">%s</div>' % html.escape(err) if err else ""
        self._send(200, (PAGE % msg).encode(),
                   [("Content-Type", "text/html; charset=utf-8"), ("Cache-Control", "no-store")])

    def do_GET(self):
        if self.path == "/check":
            return self._send(204 if self._cookie_ok() else 401)
        if self._cookie_ok():
            return self._send(303, headers=[("Location", "/")])
        self._form()

    def do_POST(self):
        n = min(int(self.headers.get("Content-Length") or 0), 4096)
        f = parse_qs(self.rfile.read(n).decode(errors="replace"))
        ip = self.headers.get("X-Real-IP", "")
        fails = [t for t in FAILS.get(ip, []) if time.time() - t < 300]
        if len(fails) >= 5:
            return self._form("Too many tries. Wait a few minutes.")
        u, p = f.get("username", [""])[0], f.get("password", [""])[0]
        ok = hmac.compare_digest(u.encode(), USER.encode()) & hmac.compare_digest(p.encode(), PASS.encode())
        if not ok:
            FAILS[ip] = fails + [time.time()]
            time.sleep(1)
            return self._form("Wrong user or password.")
        FAILS.pop(ip, None)
        self._send(303, headers=[("Location", "/"), ("Set-Cookie",
                   "%s=%s; Max-Age=%d; Path=/; HttpOnly; Secure; SameSite=Lax" % (COOKIE, TOKEN, MAXAGE))])


ThreadingHTTPServer(("127.0.0.1", 3002), H).serve_forever()
PYEOF
chmod 755 "$GATE"

cat > "$GATE_UNIT" <<EOF
[Unit]
Description=Login page for the throwaway browser
After=network.target
[Service]
ExecStart=/usr/bin/python3 $GATE
Restart=always
[Install]
WantedBy=multi-user.target
EOF

cat > "$NGINX_CONF" <<EOF
map \$http_upgrade \$tb_conn { default upgrade; '' close; }
server {
  listen $PORT ssl;
  listen [::]:$PORT ssl;
  ssl_certificate $TLS/cert.pem;
  ssl_certificate_key $TLS/key.pem;
  client_max_body_size 0;

  location = /tb-login {
    proxy_pass http://127.0.0.1:3002/;
    proxy_set_header X-Real-IP \$remote_addr;
  }
  location = /tb-check {
    internal;
    proxy_pass http://127.0.0.1:3002/check;
    proxy_pass_request_body off;
    proxy_set_header Content-Length "";
    proxy_set_header Cookie \$http_cookie;
  }
  location / {
    auth_request /tb-check;
    error_page 401 = @tb_login;
    proxy_pass http://127.0.0.1:3000;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$tb_conn;
    proxy_set_header Host \$host;
    proxy_buffering off;
    proxy_read_timeout 86400;
  }
  location @tb_login { return 302 /tb-login; }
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
#    It must start on the window manager's own display; the other one is the raw screen,
#    and a window there comes up with no address bar.
cat > "$WATCHDOG" <<EOF
#!/bin/sh
C=$NAME
while true; do
  sleep 2
  docker ps -q -f name=^\$C\$ | grep -q . || continue
  docker exec \$C pgrep -f /usr/lib/chromium/chromium >/dev/null && continue
  LP=\$(pgrep -x labwc | head -1); [ -n "\$LP" ] || continue
  PARENT=\$(tr '\0' '\n' < /proc/\$LP/environ | sed -n 's/^WAYLAND_DISPLAY=//p')
  WD=\$(docker exec \$C sh -c 'ls /config/.XDG 2>/dev/null' | grep -E '^wayland-[0-9]+\$' | grep -vx "\$PARENT" | head -1)
  [ -n "\$WD" ] || continue
  sleep 1
  docker exec \$C pgrep -f /usr/lib/chromium/chromium >/dev/null && continue
  docker exec -d -u abc -e HOME=/config -e DISPLAY=:1 -e PIXELFLUX_WAYLAND=true \\
    -e WAYLAND_DISPLAY=\$WD -e XDG_RUNTIME_DIR=/config/.XDG \$C wrapped-chromium --hide-crash-restore-bubble
  logger -t $NAME "reopened chromium"
  sleep 5
done
EOF
chmod 755 "$WATCHDOG"
cat > "$UNIT" <<EOF
[Unit]
Description=Reopen Chromium in the throwaway browser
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
  page=$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1:$PORT/tb-login" || true)
  [ "$code" = 200 ] && [ "$page" = 200 ] && break
  sleep 2
done
[ "$code" = 200 ] || die "the browser did not come up; see: docker logs $NAME"
[ "$page" = 200 ] || die "the login page did not come up; see: systemctl status browser-login nginx"

# 6. Welcome screen: every login shell shows the URL and login (read fresh, so a new IP shows).
cat > "$WELCOME" <<EOF
# Throwaway browser login, shown at every shell login. Added by throwaway-browser.sh.
case \$- in *i*) ;; *) return 0 2>/dev/null || exit 0 ;; esac
[ -r $INFO ] || return 0 2>/dev/null || exit 0
_tb_ip=\$(hostname -I 2>/dev/null | awk '{print \$1}')
_tb_user=\$(sed -n 's/^User: *//p' $INFO)
_tb_pass=\$(sed -n 's/^Password: *//p' $INFO)
_tb_state=\$(docker inspect -f '{{.State.Status}}' $NAME 2>/dev/null || echo "not found")
printf '\n  \033[1;36mThrowaway browser\033[0m (%s)\n' "\$_tb_state"
printf '  \033[33mURL:\033[0m       \033[1;32mhttps://%s:$PORT/\033[0m\n' "\${_tb_ip:-<this-box-ip>}"
printf '  \033[33mUser:\033[0m      \033[1;32m%s\033[0m\n' "\$_tb_user"
printf '  \033[33mPassword:\033[0m  \033[1;32m%s\033[0m\n\n' "\$_tb_pass"
unset _tb_ip _tb_user _tb_pass _tb_state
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
printf 'URL: %s\nUser: %s\nPassword: %s\n' "$URL" "$USER_NAME" "$PASS" > "$INFO"

spin_end ok
cat <<EOF

  Throwaway browser is ready

  URL:       $URL
  User:      $USER_NAME
  Password:  $PASS

  Your browser will warn about the certificate the first time: click Advanced, then Proceed.
  Saved to $INFO
  Remove it: $REMOVE

EOF
