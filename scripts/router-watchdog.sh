#!/bin/sh
# Restart the router VM, once, when it stops passing internet.
# Runs on the Proxmox host once a minute. See ../jump-container.md
#
#   sh router-watchdog.sh install <router vmid> <jump container id>
#   sh router-watchdog.sh uninstall
#
# "Through the router" = ping from the host. "Direct" = ping from the jump
# container. Both failing means the provider is down: nothing is restarted.

BIN=/usr/local/sbin/router-watchdog
CONF=/etc/router-watchdog.conf
UNIT=/etc/systemd/system/router-watchdog

if [ "$1" = install ]; then
	[ -n "$2" ] && [ -n "$3" ] || { echo "usage: sh $0 install <router vmid> <jump container id>"; exit 1; }
	cp "$0" $BIN && chmod +x $BIN
	printf 'ROUTER=%s\nJUMP=%s\n' "$2" "$3" > $CONF
	printf '[Unit]\nDescription=Restart the router VM if it stops passing internet\n\n[Service]\nType=oneshot\nExecStart=%s\n' $BIN > $UNIT.service
	printf '[Unit]\nDescription=Check the router once a minute\n\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\n\n[Install]\nWantedBy=timers.target\n' > $UNIT.timer
	systemctl daemon-reload
	systemctl enable --now router-watchdog.timer
	exit
fi
if [ "$1" = uninstall ]; then
	systemctl disable --now router-watchdog.timer
	rm -f $BIN $CONF $UNIT.service $UNIT.timer
	systemctl daemon-reload
	exit
fi

[ -n "$ROUTER" ] || . $CONF
STATE=${STATE:-/run/router-watchdog}
UPTIME_FILE=${UPTIME_FILE:-/proc/uptime}
TARGETS="1.1.1.1 8.8.8.8"
FAILS=5        # bad minutes in a row before a restart
BOOT_WAIT=600  # seconds after the host boots

# online [command prefix]: true if any target answers
online() {
	for t in $TARGETS; do
		"$@" ping -c1 -W3 "$t" >/dev/null 2>&1 && return 0
	done
	return 1
}

mkdir -p "$STATE"
up=$(cut -d. -f1 "$UPTIME_FILE")
[ "$up" -ge $BOOT_WAIT ] || exit 0

# Only a running, unlocked router: never undo a manual stop or a backup.
if ! qm status "$ROUTER" | grep -q 'status: running' || qm config "$ROUTER" | grep -q '^lock:'; then
	rm -f "$STATE/bad"
	exit 0
fi

if online; then
	rm -f "$STATE/bad" "$STATE/restarted"
	exit 0
fi
if ! online pct exec "$JUMP" --; then
	rm -f "$STATE/bad"
	exit 0
fi
[ -e "$STATE/restarted" ] && exit 0

bad=$(($(cat "$STATE/bad" 2>/dev/null || echo 0) + 1))
if [ $bad -lt $FAILS ]; then
	echo $bad > "$STATE/bad"
	exit 0
fi
rm -f "$STATE/bad"
: > "$STATE/restarted"
logger -t router-watchdog "no internet through VM $ROUTER for $FAILS minutes, direct works: restarting it"
qm shutdown "$ROUTER" --forceStop 1 --timeout 60
qm start "$ROUTER"
