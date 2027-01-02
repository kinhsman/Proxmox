#!/usr/bin/env bash
# Jump container installer. Run in the Proxmox host shell:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/kinhsman/Proxmox/main/scripts/jump-container.sh)"
#
# Makes a small always-on container that gets you in when the router VM is
# broken: Tailscale exit node, a browser terminal (one email code and you are
# in) and the Proxmox web page behind a Cloudflare email login, and a rule that restarts a stuck router.
# See ../jump-container.md
#
# Already have the box and only want "email code, then you are in"?
#
#   bash jump-container.sh signin

set -euo pipefail
umask 022 # Proxmox cannot unpack a container under a stricter one

RAW=${RAW:-https://raw.githubusercontent.com/kinhsman/Proxmox/main}
IFACES=${IFACES:-/etc/network/interfaces}
SYSNET=${SYSNET:-/sys/class/net}
LOG=${LOG:-/var/log/jump-container-install.log}
WATCHDOG_SRC=${WATCHDOG_SRC:-}
CF=https://api.cloudflare.com/client/v4
TS=https://api.tailscale.com/api/v2

exec 3>&1
G= R= B= N=
if [ -t 3 ]; then G=$'\e[32m' R=$'\e[31m' B=$'\e[1m' N=$'\e[0m'; fi

# ---------- talking to you ----------

say() { printf '%s\n' "$*" >&3; }
die() { ERR="$*"; exit 1; }

# ask VAR "question" [default]
ask() {
	local _a
	printf '%s%s: ' "$2" "${3:+ [$3]}" >&3
	IFS= read -r _a || die "No more input."
	printf -v "$1" '%s' "${_a:-${3:-}}"
}
ask_secret() {
	local _a
	printf '%s (hidden): ' "$2" >&3
	IFS= read -rs _a || die "No more input."
	printf '\n' >&3
	printf -v "$1" '%s' "$_a"
}
# confirm "question" y|n
confirm() {
	local a hint='[y/N]'
	[ "$2" = y ] && hint='[Y/n]'
	ask a "$1 $hint"
	[[ ${a:-$2} =~ ^[Yy] ]]
}

# ---------- steps with a spinner ----------

SPIN_PID= STEP= NUM=0 TOTAL=0 ERR= BAD=0

spin() {
	local f=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0
	while :; do
		printf '\r  %s %s ' "${f[i++ % 10]}" "$1" >&3
		command sleep 0.1
	done
}
start_spin() { if [ -t 3 ]; then spin "$1" & SPIN_PID=$!; fi; }
stop_spin() {
	[ -n "$SPIN_PID" ] || return 0
	kill "$SPIN_PID" 2>/dev/null || true
	wait "$SPIN_PID" 2>/dev/null || true
	SPIN_PID=
	printf '\r\033[K' >&3
}
# step "title" function [args]: a failing command stops the whole script
step() {
	NUM=$((NUM + 1))
	STEP="[$NUM/$TOTAL] $1"
	shift
	printf '\n=== %s\n' "$STEP" >>"$LOG"
	start_spin "$STEP"
	"$@" >>"$LOG" 2>&1
	stop_spin
	say "  ${G}✔${N} $STEP"
	STEP=
}
# check "title" function [args]: a failure is shown and counted, not fatal
check() {
	local title=$1
	shift
	printf '\n=== check: %s\n' "$title" >>"$LOG"
	start_spin "$title"
	if "$@" >>"$LOG" 2>&1; then
		stop_spin
		say "  ${G}✔${N} $title"
	else
		stop_spin
		say "  ${R}✘${N} $title"
		BAD=$((BAD + 1))
	fi
}
on_exit() {
	local rc=$?
	stop_spin
	[ $rc -eq 0 ] && return
	[ -n "$STEP" ] && say "  ${R}✘${N} $STEP"
	say ""
	say "${R}${B}It stopped.${N} ${ERR:-A command failed in this step.}"
	if [ -n "$STEP" ]; then
		say "Last lines of the log:"
		tail -n 6 "$LOG" | sed 's/^/    /' >&3
		say "Full log: $LOG"
		say "Fix it and run the same line again. It reuses what is already there."
	fi
}
trap on_exit EXIT
trap 'ERR="Stopped by you."; exit 130' INT

# ---------- small helpers ----------

# j 'python expression' [args]: read from the last reply in $BODY (d), args as a
j() {
	python3 -I -c 'import json, sys
v = eval(sys.argv[1], {"d": json.load(sys.stdin), "a": sys.argv[2:]})
if isinstance(v, bool): v = str(v).lower()
if isinstance(v, list): v = "\n".join(str(x) for x in v)
print("" if v is None else v)' "$@" <<<"$BODY"
}
# jmake 'python expression' args: print it as JSON
jmake() {
	python3 -I -c 'import json, sys
print(json.dumps(eval(sys.argv[1], {"a": sys.argv[2:]}), separators=(",", ":")))' "$@"
}

BODY= CODE=
# call METHOD URL TOKEN [BODY]: the token goes in on stdin, never on the command line
call() {
	local out
	out=$(printf 'header = "Authorization: Bearer %s"\n' "$3" |
		curl -sS -K - -X "$1" -H 'Content-Type: application/json' --max-time 30 \
			${4:+--data-binary "$4"} -w '\n%{http_code}' "$2") || { BODY='{}' CODE=000; return 1; }
	CODE=${out##*$'\n'}
	BODY=${out%$'\n'*}
	[ "${CODE:0:1}" = 2 ]
}
why() { j '"; ".join(e.get("message", "") for e in d.get("errors") or []) or d.get("message", "")' 2>/dev/null || true; }
cf() { call "$1" "$CF$2" "$CF_TOKEN" "${3:-}" || die "Cloudflare refused $1 ${2%%\?*}: $(why) (HTTP $CODE)"; }
ts() { call "$1" "$TS$2" "$TS_TOKEN" "${3:-}" || die "Tailscale refused $1 $2: $(why) (HTTP $CODE)"; }
ct() { pct exec "$CTID" -- "$@" </dev/null; }

# After the email code Cloudflare signs a short-lived SSH certificate for that
# email, so the browser terminal needs no second login. No key stays on the box.
auto_login() {
	local ca
	call GET "$CF/accounts/$ACC/access/apps/$APPID/ca" "$CF_TOKEN" || cf POST "/accounts/$ACC/access/apps/$APPID/ca"
	ca=$(j '(d.get("result") or {}).get("public_key", "")')
	[ -n "$ca" ] || die "Cloudflare gave no certificate key."
	printf '%s\n' "$ca" | pct exec "$CTID" -- sh -c 'cat > /etc/ssh/jump-ca.pub && chmod 644 /etc/ssh/jump-ca.pub &&
		echo "TrustedUserCAKeys /etc/ssh/jump-ca.pub" > /etc/ssh/sshd_config.d/20-jump-ca.conf && sshd -t && systemctl restart ssh'
}

# an earlier jump container is known by the note this script puts on it, or by its name
find_jump() {
	local id name
	while read -r id name; do
		[ -n "$id" ] || continue
		if [[ $name == *-jump || $(pct config "$id" </dev/null) == *jump-container.md* ]]; then
			echo "$id $name"
			break
		fi
	done <<<"$(pct list | awk 'NR > 1 { print $1, $NF }')"
}

# ---------- before asking anything ----------

[ "$(id -u)" = 0 ] || die "Run this as root in the Proxmox host shell."
command -v pveversion >/dev/null || die "This is not a Proxmox host (pveversion not found)."
for c in pct qm pvesm pveam pvesh python3 curl ip; do
	command -v "$c" >/dev/null || die "Missing tool: $c"
done
(umask 077; : >"$LOG")

# ---------- signin: switch it on for a box that is already running ----------

if [ "${1:-}" = signin ]; then
	old=$(find_jump)
	[ -n "$old" ] || die "No jump container on this server. Run the installer without 'signin'."
	CTID=${old%% *} NAME=${old#* }
	# the account number sits in the box's tunnel token; nothing else is kept from it
	ACC=$(ct cat /etc/cloudflared/token | python3 -I -c 'import base64, json, sys
t = sys.stdin.read().strip()
print(json.loads(base64.b64decode(t + "=" * (-len(t) % 4)))["a"])' 2>/dev/null) ||
		die "$NAME has no Cloudflare tunnel yet. Run the installer without 'signin'."
	say "${B}Sign in after the email code, for $NAME${N}"
	say ""
	say "${B}Cloudflare token${N} (used now, never saved):"
	say "  1. Open https://dash.cloudflare.com/profile/api-tokens"
	say "  2. 'Create Token', then 'Create Custom Token' -> 'Get started'"
	say "  3. One permission:  Account | Access: Apps and Policies | Edit"
	say "  4. 'Continue to summary' -> 'Create Token'. Copy it and paste it here"
	while :; do
		ask_secret CF_TOKEN "Cloudflare token"
		call GET "$CF/accounts/$ACC/access/apps?per_page=200" "$CF_TOKEN" && break
		say "  ${R}Cloudflare did not accept that token${N}: $(why) (HTTP $CODE). Try again."
	done
	APPID=$(j 'next((x["id"] for x in d["result"] if x.get("name") == a[0]), "")' "$NAME web terminal")
	[ -n "$APPID" ] || die "Cloudflare has no login lock named '$NAME web terminal'."
	TERMH=$(j 'next(x.get("domain", "") for x in d["result"] if x["id"] == a[0])' "$APPID")
	say ""
	TOTAL=1
	step "Signing you in after the email code" auto_login
	say ""
	say "${G}${B}All done.${N} Open https://$TERMH in a private window."
	say "Now delete the token: https://dash.cloudflare.com/profile/api-tokens"
	exit 0
fi

say "${B}Jump container setup${N}"
say "A way into this server when the router is broken. Enter keeps the [value]."
say "Nothing changes until you answer yes to 'Start?'."
say ""

# ---------- questions ----------

REPLACE=
old=$(find_jump)
defname=$(hostname -s | sed 's/pve$//; s/-*$//')
defname=${defname:-site}-jump
if [ -n "$old" ]; then
	if confirm "Found a jump container: ${old%% *} (${old#* }). Replace it?" y; then
		REPLACE=${old%% *} defname=${old#* }
	fi
fi

while :; do
	ask NAME "Container name" "$defname"
	[[ $NAME =~ ^[a-z0-9]([a-z0-9-]{0,50}[a-z0-9])?$ ]] && break
	say "  Use small letters, numbers and dashes."
done

defid=${REPLACE:-$(pvesh get /cluster/nextid)}
while :; do
	ask CTID "Container number" "$defid"
	[[ $CTID =~ ^[0-9]+$ ]] && [ "$CTID" -ge 100 ] || { say "  A number, 100 or higher."; continue; }
	[ "$CTID" = "$REPLACE" ] && break
	if qm status "$CTID" >/dev/null 2>&1 || pct status "$CTID" >/dev/null 2>&1; then
		say "  $CTID is taken."
		continue
	fi
	break
done

stores=$(pvesm status -content rootdir | awk 'NR > 1 && $3 == "active" { print $1 }')
[ -n "$stores" ] || die "No active storage can hold a container disk."
defstore=$(grep -m1 -E '^local-(zfs|lvm)$' <<<"$stores" || head -1 <<<"$stores")
while :; do
	ask STORE "Storage for its disk ($(echo $stores))" "$defstore"
	grep -qx -- "$STORE" <<<"$stores" && break
	say "  Pick one from the list."
done

bridges=$(ip -o link show type bridge | awk -F': ' '{ print $2 }' | cut -d@ -f1 | grep -v '^fwbr' || true)
[ -n "$bridges" ] || die "No network bridge found."
addrs=$(ip -o -4 addr show | awk '{ print $2, $4 }')
defroute=$(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev" && !f) { print $(i + 1); f = 1 } }')
# phys BRIDGE: its real network ports
phys() {
	local p out=
	for p in "$SYSNET/$1/brif/"*; do
		if [ -e "$SYSNET/${p##*/}/device" ]; then out="$out ${p##*/}"; fi
	done
	echo "${out# }"
}
addr_of() { awk -v i="$1" '$1 == i && !f { print $2; f = 1 }' <<<"$addrs"; }
is_bridge() { grep -qx -- "$1" <<<"$bridges"; }

say ""
say "Bridges on this server (name, address, network port):"
defwan=
for b in $bridges; do
	say "  $b  $(addr_of "$b")  $(phys "$b")"
	if [ -z "$defwan" ] && [ -n "$(phys "$b")" ] && [ "$b" != "$defroute" ]; then defwan=$b; fi
done
defwan=${defwan:-${defroute:-$(head -1 <<<"$bridges")}}
while :; do
	ask WAN "Bridge on the modem side (internet side)" "$defwan"
	is_bridge "$WAN" && break
	say "  Pick one from the list."
done

defpriv=
for b in $bridges; do
	if [ "$b" != "$WAN" ] && [ -z "$(phys "$b")" ] && [[ $(addr_of "$b") == 169.254.*/30 ]]; then
		defpriv=$b
		break
	fi
done
if [ -z "$defpriv" ]; then
	i=2
	while is_bridge "vmbr$i" || grep -qE "^(auto|iface) vmbr$i( |\$)" "$IFACES"; do i=$((i + 1)); done
	defpriv=vmbr$i
fi
while :; do
	ask PRIV "Private bridge (this server to the container)" "$defpriv"
	if ! [[ $PRIV =~ ^vmbr[0-9]+$ ]] || [ "$PRIV" = "$WAN" ]; then
		say "  A name like vmbr2, not the modem bridge."
	elif [ -n "$(phys "$PRIV")" ]; then
		say "  $PRIV has a network port. Pick one with none."
	elif is_bridge "$PRIV" && [ -z "$(addr_of "$PRIV")" ]; then
		say "  $PRIV exists but has no address. Pick another."
	else
		break
	fi
done

# net30 ADDRESS BRIDGE: print "server-ip container-ip", or why not
net30() {
	python3 -I -c 'import ipaddress, sys
want, br = sys.argv[1], sys.argv[2]
def no(msg): print(msg); sys.exit(1)
try:
    i = ipaddress.IPv4Interface(want if "/" in want else want + "/30")
except ValueError:
    no("That is not an address. Example: 169.254.100.1/30")
if i.network.prefixlen != 30: no("It must be a /30.")
hosts = list(i.network.hosts())
if i.ip not in hosts: no("Use one of the two middle addresses, such as %s." % hosts[0])
for line in sys.stdin:
    p = line.split()
    if len(p) == 2 and p[0] != br and ipaddress.IPv4Interface(p[1]).network.overlaps(i.network):
        no("%s is already in use on %s." % (i.network, p[0]))
print(i.ip, hosts[1] if hosts[0] == i.ip else hosts[0])' "$1" "$2" <<<"$addrs"
}
have=$(addr_of "$PRIV")
while :; do
	ask cidr "This server's private address (/30)" "${have:-169.254.100.1/30}"
	if ! out=$(net30 "$cidr" "$PRIV"); then say "  $out"; continue; fi
	read -r HOSTIP CTIP <<<"$out"
	if [ -n "$have" ] && [ "$have" != "$HOSTIP/30" ]; then
		say "  $PRIV already has $have. Use that."
		continue
	fi
	break
done

vms=$(qm list | awk 'NR > 1 && $3 == "running" { print $1, $2 }')
defrouter=$(awk 'tolower($2) ~ /wrt|router/ && !f { print $1; f = 1 }' <<<"$vms")
say ""
say "Running VMs:"
say "$(sed 's/^/  /' <<<"$vms")"
while :; do
	ask ROUTER "Router VM to restart if it gets stuck (number, or none)" "${defrouter:-none}"
	[ "$ROUTER" = none ] && break
	awk -v v="$ROUTER" '$1 == v { ok = 1 } END { exit !ok }' <<<"$vms" && break
	say "  Pick a running VM from the list, or none."
done

PVEWEB=
if confirm "Also publish the Proxmox web page?" y; then PVEWEB=1; fi

say ""
while :; do
	ask EMAIL "Your email (Cloudflare sends the login code there)"
	LOGIN=${EMAIL%@*}
	LOGIN=${LOGIN,,}
	if ! [[ $EMAIL =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
		say "  That does not look like an email."
	elif ! [[ $LOGIN =~ ^[a-z0-9_][a-z0-9._-]{0,31}$ ]]; then
		say "  The part before @ becomes your user name, and Linux cannot use this one. Try another email."
	else
		break
	fi
done
while :; do
	ask_secret PW "Password for sudo (root in the box), 8 or more"
	ask_secret PW2 "Same password again"
	if [ ${#PW} -lt 8 ]; then say "  Too short."
	elif [ "$PW" != "$PW2" ]; then say "  They differ."
	else break; fi
done
unset PW2

say ""
say "${B}Tailscale token${N} (used now, never saved):"
say "  1. Open https://login.tailscale.com/admin/settings/keys"
say "  2. Under 'API access tokens', press 'Generate access token...'"
say "  3. Set the expiry to 1 day, then 'Generate access token'"
say "  4. Copy the line that starts with tskey-api- and paste it here"
while :; do
	ask_secret TS_TOKEN "Tailscale token"
	if [[ $TS_TOKEN == tskey-auth-* ]]; then
		say "  That is an auth key. Use 'Generate access token' instead."
		continue
	fi
	call GET "$TS/tailnet/-/devices" "$TS_TOKEN" && break
	say "  ${R}Tailscale did not accept that token${N} (HTTP $CODE). Try again."
done

say ""
say "${B}Cloudflare token${N} (used now, never saved):"
say "  1. Open https://dash.cloudflare.com/profile/api-tokens"
say "  2. 'Create Token', then 'Create Custom Token' -> 'Get started'"
say "  3. Add these four permissions:"
say "       Account | Cloudflare Tunnel                                      | Edit"
say "       Account | Access: Apps and Policies                              | Edit"
say "       Account | Access: Organizations, Identity Providers, and Groups  | Edit"
say "       Zone    | DNS                                                    | Edit"
say "  4. Zone Resources: Include | Specific zone | your domain"
say "  5. 'Continue to summary' -> 'Create Token'. Copy it and paste it here"
while :; do
	ask_secret CF_TOKEN "Cloudflare token"
	if ! call GET "$CF/zones?per_page=50&status=active" "$CF_TOKEN"; then
		say "  ${R}Cloudflare did not accept that token${N}: $(why) (HTTP $CODE). Try again."
		continue
	fi
	zones=$(j '["%s %s %s" % (z["name"], z["id"], z["account"]["id"]) for z in d["result"]]')
	if [ -z "$zones" ]; then
		say "  That token sees no domain. Check 'Zone Resources', then paste a new one."
		continue
	fi
	pick=1
	if [ "$(wc -l <<<"$zones")" -gt 1 ]; then
		say "Domains:"
		say "$(awk '{ printf "  %d) %s\n", NR, $1 }' <<<"$zones")"
		ask pick "Which domain (number)" 1
	fi
	ACC=
	read -r ZONE ZID ACC <<<"$(sed -n "${pick//[^0-9]/}p" <<<"$zones")" || true
	[ -n "$ACC" ] || { say "  No such number."; continue; }
	missing=
	call GET "$CF/accounts/$ACC/cfd_tunnel?per_page=1" "$CF_TOKEN" || missing+=$'\n    Account | Cloudflare Tunnel'
	call GET "$CF/accounts/$ACC/access/apps?per_page=1" "$CF_TOKEN" || missing+=$'\n    Account | Access: Apps and Policies ('"$(why))"
	call GET "$CF/accounts/$ACC/access/identity_providers" "$CF_TOKEN" || missing+=$'\n    Account | Access: Organizations, Identity Providers, and Groups'
	call GET "$CF/zones/$ZID/dns_records?per_page=1" "$CF_TOKEN" || missing+=$'\n    Zone | DNS'
	[ -z "$missing" ] && break
	say "  ${R}That token is missing:${N}$missing"
	say "  Edit the token or make a new one, then paste it again."
done

# The tunnel from an earlier run, if there is one
call GET "$CF/accounts/$ACC/cfd_tunnel?name=$NAME&is_deleted=false" "$CF_TOKEN" || die "Cannot list tunnels: $(why)"
TUN=$(j 'd["result"][0]["id"] if d["result"] else ""')

# ask_host VAR "question" default: a free name under the domain
ask_host() {
	local label full content
	while :; do
		ask label "$2, before .$ZONE" "$3"
		[[ $label =~ ^[a-z0-9]([a-z0-9-]{0,50}[a-z0-9])?$ ]] || { say "  Small letters, numbers and dashes."; continue; }
		full=$label.$ZONE
		call GET "$CF/zones/$ZID/dns_records?name=$full" "$CF_TOKEN" || die "Cannot read DNS: $(why)"
		content=$(j 'd["result"][0]["content"] if d["result"] else ""')
		if [ -n "$content" ] && [[ $content != *.cfargotunnel.com ]]; then
			say "  $full is already used for something else. Pick another."
			continue
		fi
		if [ -n "$content" ] && [ "$content" != "$TUN.cfargotunnel.com" ]; then
			confirm "  $full points at another tunnel. Take it over?" n || continue
		fi
		break
	done
	printf -v "$1" '%s' "$full"
}
say ""
short=${NAME%-jump}
ask_host TERMH "Name for the web terminal" "$short-term"
PVEH=
if [ -n "$PVEWEB" ]; then
	while :; do
		ask_host PVEH "Name for the Proxmox web page" "$short-pve"
		[ "$PVEH" != "$TERMH" ] && break
		say "  It needs its own name."
	done
fi

say ""
say "${B}About to do this${N}"
say "  Container     $CTID $NAME on $STORE${REPLACE:+ (replaces the old one)}"
say "  Modem side    $WAN"
say "  Private link  $PRIV: server $HOSTIP, container $CTIP"
say "  Router rule   $ROUTER"
say "  Login         user $LOGIN, code sent to $EMAIL"
say "  Addresses     https://$TERMH ${PVEH:+ https://$PVEH}"
say ""
if ! confirm "Start?" n; then
	say "Nothing was changed."
	exit 0
fi

# ---------- the work ----------

add_bridge() {
	is_bridge "$PRIV" && return 0
	if ! grep -qE "^iface $PRIV " "$IFACES"; then
		[ ! -e "$IFACES.new" ] || die "There are unapplied network changes. Apply or revert them in the Proxmox web page first."
		cp -a "$IFACES" "$IFACES.before-jump"
		python3 -I - "$IFACES" "$PRIV" "$HOSTIP" <<'EOF'
import sys
path, br, ip = sys.argv[1:]
lines = open(path).read().split("\n")
stanza = ["auto " + br, "iface " + br + " inet static", "\taddress " + ip + "/30",
          "\tbridge-ports none", "\tbridge-stp off", "\tbridge-fd 0",
          "#private link to the jump container", ""]
at = next((i for i, l in enumerate(lines) if l.startswith("source")), len(lines))
lines[at:at] = stanza
open(path, "w").write("\n".join(lines))
EOF
	fi
	if ! ifup "$PRIV"; then
		[ -e "$IFACES.before-jump" ] && cp -a "$IFACES.before-jump" "$IFACES"
		die "Could not bring up $PRIV. The network file was put back."
	fi
}

get_template() {
	local tstore name
	tstore=$(pvesm status -content vztmpl | awk 'NR > 1 && $3 == "active" && !f { print $1; f = 1 }')
	TPL=$(pveam list "$tstore" | awk '/debian-13-standard/ { print $1 }' | sort -V | tail -1)
	[ -n "$TPL" ] && return 0
	pveam update
	name=$(pveam available --section system | awk '/debian-13-standard/ { print $2 }' | sort -V | tail -1)
	[ -n "$name" ] || die "This server is not offered a Debian 13 template."
	pveam download "$tstore" "$name"
	TPL=$tstore:vztmpl/$name
}

remove_old() {
	pct stop "$REPLACE" || true
	pct destroy "$REPLACE" --purge
}

create_ct() {
	local i
	pct create "$CTID" "$TPL" --hostname "$NAME" --unprivileged 1 --cores 1 --memory 512 --swap 256 \
		--rootfs "$STORE:4" --net0 "name=eth0,bridge=$WAN,ip=dhcp" --net1 "name=eth1,bridge=$PRIV,ip=$CTIP/30" \
		--nameserver "1.1.1.1 8.8.8.8" --onboot 1 --startup order=1 --features nesting=1 --dev0 /dev/net/tun \
		--description "Jump container. See github.com/kinhsman/Proxmox jump-container.md"
	pct start "$CTID"
	for i in $(seq 30); do
		ct true && return 0
		sleep 1
	done
	die "The container did not start."
}

# Runs first: the container sits on the modem side.
lock_down() {
	pct exec "$CTID" -- bash -s <<'EOF'
set -e
cat > /etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
# Own table only: never flush, Tailscale keeps its rules next to these.
table inet box
delete table inet box
table inet box {
	chain input {
		type filter hook input priority filter; policy drop;
		iif "lo" accept
		ct state established,related accept
		iifname "tailscale0" accept
		iifname "eth0" udp sport 67 udp dport 68 accept
		icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert, nd-router-advert } accept
	}
	chain forward {
		type filter hook forward priority filter; policy drop;
		ct state established,related accept
		iifname "tailscale0" oifname "eth0" accept
	}
}
NFT
cat > /etc/sysctl.d/99-jump.conf <<'SYS'
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.eth0.accept_ra=2
# without this only root can ping in an unprivileged container
net.ipv4.ping_group_range=0 65535
SYS
sysctl -q -p /etc/sysctl.d/99-jump.conf
nft -c -f /etc/nftables.conf
systemctl enable nftables
systemctl restart nftables
printf 'PermitRootLogin no\nPasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/10-jump.conf
systemctl restart ssh
EOF
}

install_apps() {
	ct sh -c 'for i in $(seq 30); do getent hosts pkgs.tailscale.com >/dev/null && exit 0; sleep 2; done; exit 1' ||
		die "The container has no internet. Does the modem hand out a second address on $WAN?"
	pct exec "$CTID" -- bash -s <<'EOF'
set -e
export DEBIAN_FRONTEND=noninteractive LC_ALL=C
apt-get -qq update
apt-get -qq install -y curl ca-certificates
curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg -o /usr/share/keyrings/tailscale-archive-keyring.gpg
curl -fsSL https://pkgs.tailscale.com/stable/debian/trixie.tailscale-keyring.list -o /etc/apt/sources.list.d/tailscale.list
curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' > /etc/apt/sources.list.d/cloudflared.list
apt-get -qq update
apt-get -qq install -y tailscale cloudflared sudo
EOF
}

add_login() {
	ct useradd --badname -m -s /bin/bash -G sudo "$LOGIN" || die "Linux will not make the user '$LOGIN'. Use another email."
	printf '%s:%s\n' "$LOGIN" "$PW" | pct exec "$CTID" -- chpasswd
}

join_tailscale() {
	local key
	ts POST /tailnet/-/keys '{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":false,"preauthorized":true}}},"expirySeconds":600}'
	key=$(j 'd["key"]')
	printf '%s' "$key" | pct exec "$CTID" -- sh -c 'umask 077; cat > /root/.tskey'
	if ! ct tailscale up --auth-key=file:/root/.tskey --advertise-exit-node --accept-dns=false --accept-routes=false --hostname="$NAME" --timeout=60s; then
		ct rm -f /root/.tskey
		die "The container could not join Tailscale."
	fi
	ct rm -f /root/.tskey
	BODY=$(ct tailscale status --json)
	DEV=$(j 'd["Self"]["ID"]')
	ts POST "/device/$DEV/routes" '{"routes":["0.0.0.0/0","::/0"]}'
	ts POST "/device/$DEV/key" '{"keyExpiryDisabled":true}'
}

make_tunnel() {
	[ -n "$TUN" ] && return 0
	cf POST "/accounts/$ACC/cfd_tunnel" "$(jmake '{"name": a[0], "config_src": "cloudflare"}' "$NAME")"
	TUN=$(j 'd["result"]["id"]')
}

# lock_one HOST TYPE TITLE OTP: only your email may pass
lock_one() {
	local id body
	cf GET "/accounts/$ACC/access/apps?per_page=200"
	id=$(j 'next((x["id"] for x in d["result"] if x.get("domain") == a[0]), "")' "$1")
	body=$(jmake '{"name": a[0], "type": a[1], "domain": a[2], "session_duration": "24h", "allowed_idps": [a[3]], "auto_redirect_to_identity": True, "policies": [{"name": "only the owner", "decision": "allow", "include": [{"email": {"email": a[4]}}]}]}' "$3" "$2" "$1" "$4" "$EMAIL")
	if [ -n "$id" ]; then cf PUT "/accounts/$ACC/access/apps/$id" "$body"
	else cf POST "/accounts/$ACC/access/apps" "$body"; fi
}
put_lock() {
	local otp
	cf GET "/accounts/$ACC/access/identity_providers"
	otp=$(j 'next((p["id"] for p in d["result"] if p["type"] == "onetimepin"), "")')
	if [ -z "$otp" ]; then
		cf POST "/accounts/$ACC/access/identity_providers" '{"name":"One-time PIN","type":"onetimepin","config":{}}'
		otp=$(j 'd["result"]["id"]')
	fi
	lock_one "$TERMH" ssh "$NAME web terminal" "$otp"
	APPID=$(j 'd["result"]["id"]')
	[ -z "$PVEH" ] || lock_one "$PVEH" self_hosted "$NAME Proxmox page" "$otp"
}

point_name() {
	local rid body
	cf GET "/zones/$ZID/dns_records?name=$1"
	rid=$(j 'd["result"][0]["id"] if d["result"] else ""')
	body=$(jmake '{"type": "CNAME", "name": a[0], "content": a[1] + ".cfargotunnel.com", "proxied": True}' "$1" "$TUN")
	if [ -n "$rid" ]; then cf PUT "/zones/$ZID/dns_records/$rid" "$body"
	else cf POST "/zones/$ZID/dns_records" "$body"; fi
}
publish() {
	local cfg
	cfg=$(jmake '{"config": {"ingress": [{"hostname": a[0], "service": "ssh://localhost:22"}] + ([{"hostname": a[1], "service": "https://" + a[2] + ":8006", "originRequest": {"noTLSVerify": True}}] if a[1] else []) + [{"service": "http_status:404"}]}}' "$TERMH" "$PVEH" "$HOSTIP")
	cf PUT "/accounts/$ACC/cfd_tunnel/$TUN/configurations" "$cfg"
	point_name "$TERMH"
	[ -z "$PVEH" ] || point_name "$PVEH"
}

connect_tunnel() {
	local token
	cf GET "/accounts/$ACC/cfd_tunnel/$TUN/token"
	token=$(j 'd["result"]')
	printf '%s\n' "$token" | pct exec "$CTID" -- sh -c 'read -r t && cloudflared service install "$t" >/dev/null 2>&1' ||
		die "cloudflared did not install its service."
}

router_rule() {
	local tmp
	tmp=$(mktemp)
	if [ -n "$WATCHDOG_SRC" ]; then cp "$WATCHDOG_SRC" "$tmp"
	else curl -fsSL "$RAW/scripts/router-watchdog.sh" -o "$tmp"; fi
	sh "$tmp" install "$ROUTER" "$CTID"
	rm -f "$tmp"
}

say ""
TOTAL=13
[ -n "$REPLACE" ] && TOTAL=$((TOTAL + 1))
[ "$ROUTER" = none ] && TOTAL=$((TOTAL - 1))
DEV=
step "Private link to this server" add_bridge
step "Debian template" get_template
[ -z "$REPLACE" ] || step "Removing the old container" remove_old
step "Creating the container" create_ct
step "Closing it from the internet side" lock_down
step "Installing Tailscale and cloudflared" install_apps
step "Adding your login" add_login
step "Joining Tailscale as exit node" join_tailscale
step "Creating the Cloudflare tunnel" make_tunnel
step "Putting the login lock on" put_lock
step "Signing you in after the email code" auto_login
step "Publishing the addresses" publish
step "Connecting the tunnel" connect_tunnel
[ "$ROUTER" = none ] || step "Router restart rule" router_rule

# ---------- checks ----------

services_up() {
	local s
	for s in nftables ssh tailscaled cloudflared; do ct systemctl is-active --quiet "$s" || return 1; done
}
private_link() { [ "$(ct curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "https://$HOSTIP:8006")" = 200 ]; }
on_tailscale() {
	BODY=$(ct tailscale status --json)
	[ "$(j 'd["Self"]["Online"]')" = true ]
}
tunnel_up() {
	local i
	for i in $(seq 12); do
		cf GET "/accounts/$ACC/cfd_tunnel/$TUN"
		[ "$(j 'd["result"].get("status", "")')" = healthy ] && return 0
		sleep 5
	done
	return 1
}
# a visitor with no login must be sent to the Cloudflare login page
lock_answers() {
	local i reply
	for i in $(seq 12); do
		reply=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 "https://$1/") || reply=
		echo "$1 answered: $reply"
		[[ $reply == 302\ *cloudflareaccess.com* ]] && return 0
		sleep 5
	done
	return 1
}

say ""
say "${B}Checks${N}"
check "Services running in the container" services_up
check "Reaches this server over the private link" private_link
check "Online in Tailscale" on_tailscale
check "Cloudflare tunnel connected" tunnel_up
check "Login lock on https://$TERMH" lock_answers "$TERMH"
[ -z "$PVEH" ] || check "Login lock on https://$PVEH" lock_answers "$PVEH"

say ""
if [ "$BAD" = 0 ]; then say "${G}${B}All done.${N}"
else say "${R}${B}Built, but $BAD check(s) failed.${N} Details: $LOG"; fi
say ""
say "  Web terminal   https://$TERMH   (email code, then you are in as $LOGIN)"
[ -z "$PVEH" ] || say "  Proxmox page   https://$PVEH"
say "  Exit node      pick '$NAME' in Tailscale"
say "  In the terminal, be root here:  sudo -i  (same password)"
say "  Reach this server from it:      ssh root@$HOSTIP"
if [ -n "$REPLACE" ] && call GET "$TS/tailnet/-/devices" "$TS_TOKEN" &&
	[ -n "$(j 'next((x.get("id") for x in d.get("devices", []) if x.get("hostname") == a[0] and x.get("nodeId") != a[1]), "")' "$NAME" "$DEV")" ]; then
	say ""
	say "  An older '$NAME' is still in your Tailscale list. Remove it there."
fi
say ""
say "${B}Now delete both tokens:${N}"
say "  https://login.tailscale.com/admin/settings/keys"
say "  https://dash.cloudflare.com/profile/api-tokens"
