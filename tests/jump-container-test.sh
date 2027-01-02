#!/bin/bash
# Tests scripts/jump-container.sh with fake Proxmox tools and a fake curl.
# Run as root on any Linux box with python3. It touches nothing real.
S=${1:-$(cd "$(dirname "$0")/.." && pwd)/scripts/jump-container.sh}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/sys/vmbr0/brif/enp2s0" "$T/sys/vmbr1/brif/enp3s0" "$T/sys/vmbr1/brif/tap100001i1" "$T/sys/enp2s0/device" "$T/sys/enp3s0/device"
export T

stub() { cat > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
stub pveversion <<'EOF'
#!/bin/sh
echo pve-manager/9.2
EOF
stub hostname <<'EOF'
#!/bin/sh
echo n100pve
EOF
stub sleep <<'EOF'
#!/bin/sh
exit 0
EOF
stub ifup <<'EOF'
#!/bin/sh
echo "ifup $*" >> "$T/host"
EOF
stub ip <<'EOF'
#!/bin/sh
case "$*" in
"-o link show type bridge") printf '2: vmbr0: <UP>\n3: vmbr1: <UP>\n' ;;
"-o -4 addr show") printf '4: vmbr0    inet 10.12.10.10/24 scope global vmbr0\n5: vmbr1    inet 169.254.169.254/30 scope global vmbr1\n' ;;
"-4 route show default") echo 'default via 10.12.10.1 dev vmbr0' ;;
esac
EOF
stub pvesh <<'EOF'
#!/bin/sh
echo 101
EOF
stub pvesm <<'EOF'
#!/bin/sh
printf 'Name Type Status Total Used Available %%\nlocal-zfs zfspool active 1 1 1 1%%\n'
EOF
stub pveam <<'EOF'
#!/bin/sh
echo 'local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst 123MB'
EOF
stub qm <<'EOF'
#!/bin/sh
case $1 in
list) printf ' VMID NAME STATUS MEM(MB) BOOTDISK(GB) PID\n 100001 n100wrt running 1024 1.96 1\n' ;;
status) [ "$2" = 100001 ] && echo 'status: running' || exit 2 ;;
esac
EOF
stub pct <<'EOF'
#!/bin/sh
case $1 in
list) echo 'VMID Status Lock Name'; cat "$T/pctlist" ;;
status) grep -q "^$2 " "$T/pctlist" && echo 'status: running' || exit 2 ;;
config) cat "$T/pctconfig.$2" 2>/dev/null ;;
exec)
	id=$2; shift 3
	echo "exec $id $*" >> "$T/host"
	cat >> "$T/stdin"
	case "$*" in
	"tailscale status --json") echo '{"Self":{"ID":"nFAKE","Online":true}}' ;;
	"curl "*) echo 200 ;;
	"cat /etc/cloudflared/token") cat "$T/cftoken" 2>/dev/null ;;
	esac ;;
create) umask >> "$T/umask"; echo "pct $*" >> "$T/host" ;;
*) echo "pct $*" >> "$T/host" ;;
esac
EOF
stub curl <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
a = sys.argv[1:]
T = os.environ['T']
url = next(x for x in a if x.startswith('http'))
method = a[a.index('-X') + 1] if '-X' in a else 'GET'
body = a[a.index('--data-binary') + 1] if '--data-binary' in a else ''
open(T + '/argv', 'a').write(' '.join(a) + '\n')
token = ''
if '-K' in a:
    m = re.search(r'Bearer ([^"]*)', sys.stdin.read())
    token = m.group(1) if m else ''
if '-w' in a and 'redirect_url' in a[a.index('-w') + 1]:
    sys.stdout.write('302 https://team.cloudflareaccess.com/cdn-cgi/access/login')
    sys.exit(0)
open(T + '/calls', 'a').write('%s %s %s\n' % (method, url, body))

def done(obj, code=200):
    sys.stdout.write(json.dumps(obj))
    if '-w' in a:
        sys.stdout.write('\n%d' % code)
    sys.exit(0)

ok = lambda r: done({'success': True, 'result': r})
path = url.split('/api/v2', 1)[-1] if 'tailscale' in url else url.split('/client/v4', 1)[-1]
fail = os.environ.get('FAIL')
if fail and (method + ' ' + path).find(fail) >= 0:
    done({'success': False, 'errors': [{'message': 'fake: not allowed'}]}, 403)
if 'api.tailscale.com' in url:
    if token != 'tskey-api-GOOD':
        done({'message': 'unauthorized'}, 401)
    if path.endswith('/keys'):
        done({'key': 'tskey-auth-SECRETAUTH'})
    done({'devices': []})
if token != 'cfGOOD':
    done({'success': False, 'errors': [{'message': 'Invalid API Token'}]}, 401)
if path.startswith('/zones?'):
    ok([{'id': 'z1', 'name': 'example.com', 'account': {'id': 'a1'}}])
if '/dns_records' in path:
    ok([] if method == 'GET' else {'id': 'r1'})
if '/access/identity_providers' in path:
    ok([] if method == 'GET' else {'id': 'otp1'})
if path.endswith('/ca'):
    if method == 'GET' and not os.path.exists(T + '/hasca'):
        done({'success': False, 'errors': [{'message': 'no ca'}]}, 404)
    ok({'public_key': 'ecdsa-sha2-nistp256 AAAAFAKECA open-ssh-ca@cloudflareaccess.org'})
if '/access/apps' in path:
    if method == 'GET' and os.path.exists(T + '/apps'):
        ok(json.load(open(T + '/apps')))
    ok([] if method == 'GET' else {'id': 'app1'})
if path.endswith('/token'):
    ok('SECRETTUNNELTOKEN')
if path.endswith('/configurations'):
    ok({})
if '/cfd_tunnel' in path:
    if method == 'POST':
        ok({'id': 'tun1'})
    if path.endswith('/tun1'):
        ok({'id': 'tun1', 'status': 'healthy'})
    ok([])
done({'success': False, 'errors': [{'message': 'fake: unknown ' + path}]}, 404)
EOF
printf 'echo "$@" >> "$T/watchdog"\n' > "$T/wd.sh"

# fresh [line in pct list]
fresh() {
	rm -f "$T/umask" "$T/host" "$T/stdin" "$T/calls" "$T/argv" "$T/watchdog" "$T/log" "$T/out" "$T/interfaces".* "$T/pctconfig".* "$T/hasca" "$T/apps" "$T/cftoken"
	: > "$T/host"; : > "$T/stdin"; : > "$T/calls"; : > "$T/argv"; : > "$T/watchdog"
	printf '%s\n' "$1" > "$T/pctlist"
	printf 'auto lo\niface lo inet loopback\n\nauto vmbr0\niface vmbr0 inet static\n\taddress 10.12.10.10/24\n\nsource /etc/network/interfaces.d/*\n' > "$T/interfaces"
	cp "$T/interfaces" "$T/interfaces.orig"
}
# run answer...
run() {
	umask 022
	printf '%s\n' "$@" | env PATH="$T/bin:$PATH" IFACES="$T/interfaces" SYSNET="$T/sys" \
		LOG="$T/log" WATCHDOG_SRC="$T/wd.sh" FAIL="$FAIL" bash "$S" $MODE > "$T/out" 2>&1
	rc=$?
}

n=0 failed=0
check() {
	n=$((n+1))
	if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want $3, got $2)"; failed=$((failed+1)); fi
}
yes_if() { "$@" >/dev/null 2>&1 && echo yes || echo no; }
count() { grep -c -- "$1" "$2" 2>/dev/null; }
line() { grep -n -- "$1" "$2" | "${3:-head}" -1 | cut -d: -f1; }

# Questions in order: name, number, storage, modem bridge, private bridge,
# address, router, web page, email, password, again, Tailscale token,
# Cloudflare token, terminal name, web name, start
FRONT=("" "" "" "" "" "" "" "")
WHO=(jane.doe@example.com secretpass1 secretpass1)
KEYS=(tskey-api-GOOD cfGOOD)

echo "--- all defaults"
fresh ""; run "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "finishes" "$rc" 0
check "container: number, name, both cards" "$(yes_if grep -q 'pct create 101 .*--hostname n100-jump .*bridge=vmbr1,ip=dhcp.*bridge=vmbr2,ip=169.254.100.2/30' "$T/host")" yes
check "container is made with the normal file mask" "$(cat "$T/umask" 2>/dev/null)" 0022
check "log is private" "$(stat -c %a "$T/log" 2>/dev/null)" 600
check "private bridge written" "$(count 'address 169.254.100.1/30' "$T/interfaces")" 1
check "bridge goes before the source line" "$(yes_if test "$(line 'auto vmbr2' "$T/interfaces")" -lt "$(line '^source ' "$T/interfaces")")" yes
check "login name comes from the email" "$(yes_if grep -q 'useradd .*jane\.doe' "$T/stdin" "$T/host")" yes
check "password goes in on stdin" "$(count '^jane.doe:secretpass1$' "$T/stdin")" 1
check "firewall is set before any download" "$(yes_if test "$(line 'table inet box' "$T/stdin")" -lt "$(line 'apt-get' "$T/stdin")")" yes
check "normal users can ping" "$(yes_if grep -q 'net.ipv4.ping_group_range=0 65535' "$T/stdin")" yes
check "sudo is installed" "$(yes_if grep -qE 'apt-get .*install .*sudo' "$T/stdin")" yes
check "your login can become root" "$(yes_if grep -q 'useradd .*-G sudo .*jane\.doe' "$T/host")" yes
check "says how to become root" "$(yes_if grep -q 'sudo -i' "$T/out")" yes
check "asks Cloudflare for a login certificate, terminal only" "$(count 'POST .*/access/apps/app1/ca' "$T/calls")" 1
check "the box gets the certificate key" "$(yes_if grep -q 'AAAAFAKECA' "$T/stdin")" yes
check "ssh is told to trust it" "$(yes_if grep -q 'TrustedUserCAKeys /etc/ssh/jump-ca.pub' "$T/stdin" "$T/host")" yes
check "exit node approved" "$(yes_if grep -q 'POST .*/device/nFAKE/routes .*0.0.0.0/0.*::/0' "$T/calls")" yes
check "key expiry off" "$(yes_if grep -q 'POST .*/device/nFAKE/key .*true' "$T/calls")" yes
check "lock for both names" "$(count 'POST .*/access/apps ' "$T/calls")" 2
check "lock allows only that email" "$(yes_if grep -q 'POST .*/access/apps .*jane\.doe@example\.com' "$T/calls")" yes
check "lock first, then routes" "$(yes_if test "$(line 'POST .*/access/apps ' "$T/calls" tail)" -lt "$(line 'PUT .*/configurations' "$T/calls")")" yes
check "lock first, then DNS" "$(yes_if test "$(line 'POST .*/access/apps ' "$T/calls" tail)" -lt "$(line 'POST .*/dns_records' "$T/calls")")" yes
check "two addresses published" "$(count 'POST .*/dns_records' "$T/calls")" 2
check "router restart rule installed" "$(cat "$T/watchdog")" "install 100001 101"
leaks=0
for secret in tskey-api-GOOD cfGOOD secretpass1 tskey-auth-SECRETAUTH SECRETTUNNELTOKEN; do
	grep -q -- "$secret" "$T/out" "$T/log" "$T/argv" "$T/host" && leaks=$((leaks+1))
done
check "no secret on screen, in the log or on a command line" "$leaks" 0
check "shows each step as done" "$(yes_if grep -q '✔.*Creating the container' "$T/out")" yes
check "shows the lock step as done" "$(yes_if grep -q '✔.*login lock' "$T/out")" yes

echo "--- said no at Start"
fresh ""; run "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" n
check "no container made" "$(count 'pct create' "$T/host")" 0
check "nothing changed at Cloudflare or Tailscale" "$(grep -cE '^(POST|PUT|DELETE)' "$T/calls")" 0
check "network file untouched" "$(yes_if cmp -s "$T/interfaces" "$T/interfaces.orig")" yes

echo "--- the login lock fails"
fresh ""; FAIL="POST /accounts/a1/access/apps" run "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "stops with an error" "$(yes_if test "$rc" -ne 0)" yes
check "no routes published" "$(count '/configurations' "$T/calls")" 0
check "no DNS published" "$(count 'POST .*/dns_records' "$T/calls")" 0
check "names the failed step" "$(yes_if grep -q '✘.*login lock' "$T/out")" yes
check "shows what Cloudflare said" "$(yes_if grep -q 'fake: not allowed' "$T/out")" yes
check "says where the log is" "$(yes_if grep -q "$T/log" "$T/out")" yes

echo "--- wrong Tailscale token first"
fresh ""; run "${FRONT[@]}" "${WHO[@]}" tskey-api-WRONG tskey-api-GOOD cfGOOD "" "" y
check "asks again, then finishes" "$rc" 0
check "says the token was refused" "$(yes_if grep -qi 'did not accept' "$T/out")" yes

echo "--- own private address"
fresh ""; run "" "" "" "" "" 10.12.10.1/30 10.99.0.5/30 "" "" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "refuses a range already in use" "$(yes_if grep -q 'already in use' "$T/out")" yes
check "uses the other address of the /30" "$(yes_if grep -q 'bridge=vmbr2,ip=10.99.0.6/30' "$T/host")" yes

echo "--- no Proxmox web page"
fresh ""; run "" "" "" "" "" "" "" n "${WHO[@]}" "${KEYS[@]}" "" y
check "one lock, one address" "$(count 'POST .*/access/apps ' "$T/calls") $(count 'POST .*/dns_records' "$T/calls")" "1 1"

echo "--- a jump container is already there"
fresh "10003 running n100-jump"; run y "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" n
check "gets as far as Start" "$(yes_if grep -q 'Nothing was changed' "$T/out")" yes
check "keeps it until Start" "$(count 'pct destroy' "$T/host")" 0
fresh "10003 running n100-jump"; run y "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "replaces it under the same number" "$(yes_if test "$(line 'pct destroy 10003' "$T/host")" -lt "$(line 'pct create 10003' "$T/host")")" yes

echo "--- a jump container with another name"
fresh "10003 running n100-exit-node"; echo 'description: Jump container. See github.com/kinhsman/Proxmox jump-container.md%0A' > "$T/pctconfig.10003"
run y "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "is found and replaced" "$(yes_if grep -q 'pct destroy 10003' "$T/host")" yes
check "keeps its name" "$(yes_if grep -q 'pct create 10003 .*--hostname n100-exit-node ' "$T/host")" yes
fresh "10005 running webserver"; run "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" n
check "another container is not offered" "$(count 'Found a jump container' "$T/out")" 0

echo "--- a certificate is already there"
fresh ""; touch "$T/hasca"; run "${FRONT[@]}" "${WHO[@]}" "${KEYS[@]}" "" "" y
check "finishes with the old one" "$rc" 0
check "does not make a second one" "$(count 'POST .*/ca ' "$T/calls")" 0
check "the box still gets it" "$(yes_if grep -q 'AAAAFAKECA' "$T/stdin")" yes

# a running box as the installer left it: its tunnel token and its two locks
running_box() {
	fresh "10003 running n100-exit-node"
	echo 'description: Jump container. See github.com/kinhsman/Proxmox jump-container.md%0A' > "$T/pctconfig.10003"
	printf '{"a":"a1","t":"tun1","s":"SECRETTUNNELSECRET"}' | base64 -w0 > "$T/cftoken"
	printf '%s' '[{"id":"app8","type":"self_hosted","domain":"pve.example.com","name":"n100-exit-node Proxmox page"},
		{"id":"app9","type":"ssh","domain":"term.example.com","name":"n100-exit-node web terminal"}]' > "$T/apps"
}
MODE=signin

echo "--- signin: only the Cloudflare token"
running_box; run cfGOOD
check "finishes on that one answer" "$rc" 0
check "certificate for the terminal only" "$(count 'POST .*/accounts/a1/access/apps/app9/ca' "$T/calls")" 1
check "that is the only change at Cloudflare" "$(grep -cE '^(POST|PUT|DELETE)' "$T/calls")" 1
check "Tailscale is left alone" "$(count 'tailscale' "$T/calls")" 0
check "the box gets the key" "$(yes_if grep -q 'AAAAFAKECA' "$T/stdin")" yes
check "ssh is told to trust it" "$(yes_if grep -q 'TrustedUserCAKeys /etc/ssh/jump-ca.pub' "$T/host")" yes
check "the box is not rebuilt" "$(grep -cE '^pct (create|destroy|stop)' "$T/host")" 0
check "says where to try it" "$(yes_if grep -q 'https://term.example.com' "$T/out")" yes
leaks=0
for secret in cfGOOD SECRETTUNNELSECRET "$(cat "$T/cftoken")"; do
	grep -q -- "$secret" "$T/out" "$T/log" "$T/argv" "$T/host" && leaks=$((leaks+1))
done
check "no secret on screen, in the log or on a command line" "$leaks" 0

echo "--- signin: wrong token first"
running_box; run cfWRONG cfGOOD
check "asks again, then finishes" "$rc" 0

echo "--- signin: no terminal lock at Cloudflare"
running_box; echo '[]' > "$T/apps"; run cfGOOD
check "stops" "$(yes_if test "$rc" -ne 0)" yes
check "says what is missing" "$(yes_if grep -q 'n100-exit-node web terminal' "$T/out")" yes
check "box untouched" "$(count 'jump-ca' "$T/host")" 0

echo "--- signin: no jump container"
fresh "10005 running webserver"; run cfGOOD
check "stops and says so" "$(yes_if grep -q 'No jump container' "$T/out")" yes
MODE=

echo "$((n-failed))/$n passed"
[ $failed -eq 0 ]
