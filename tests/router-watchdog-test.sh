#!/bin/sh
# Tests scripts/router-watchdog.sh with pretend qm, pct and ping.
# Run on any Linux box. It touches no real VM.
S=${1:-$(dirname "$0")/../scripts/router-watchdog.sh}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"

cat > "$T/bin/qm" <<'EOF'
#!/bin/sh
case $1 in
status) echo "status: ${VM_STATUS:-running}" ;;
config) echo "cores: 1"; [ -z "$VM_LOCK" ] || echo "lock: $VM_LOCK" ;;
*) echo "$*" >> "$CALLS" ;;
esac
EOF
cat > "$T/bin/pct" <<'EOF'
#!/bin/sh
# pct exec <id> -- <command...>
shift 3
VIA_CT=1 exec "$@"
EOF
cat > "$T/bin/ping" <<'EOF'
#!/bin/sh
if [ -n "$VIA_CT" ]; then [ "${DIRECT:-ok}" = ok ]; else [ "${THROUGH:-ok}" = ok ]; fi
EOF
printf '#!/bin/sh\nexit 0\n' > "$T/bin/logger"
chmod +x "$T/bin/"*

export PATH="$T/bin:$PATH" CALLS="$T/calls" ROUTER=100 JUMP=101 STATE="$T/state" UPTIME_FILE="$T/uptime"

n=0 failed=0
fresh() { rm -rf "$STATE" "$CALLS"; : > "$CALLS"; echo "5000.0 1.0" > "$T/uptime"; }
run() { i=0; while [ $i -lt "$1" ]; do sh "$S"; i=$((i+1)); done; }
restarts() { grep -c '^start 100$' "$CALLS"; }
check() {
	n=$((n+1))
	if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (want $3, got $2)"; failed=$((failed+1)); fi
}

fresh; THROUGH=ok run 20
check "healthy router is left alone" "$(restarts)" 0

fresh; THROUGH=bad run 4
check "4 bad minutes: nothing yet" "$(restarts)" 0
THROUGH=bad run 1
check "5th bad minute: one restart" "$(restarts)" 1
check "it stops the router before starting it" "$(head -1 "$CALLS")" "shutdown 100 --forceStop 1 --timeout 60"
THROUGH=bad run 30
check "still bad: no second restart" "$(restarts)" 1
THROUGH=ok run 1; THROUGH=bad run 5
check "worked again, then bad again: restarts again" "$(restarts)" 2

fresh; THROUGH=bad DIRECT=bad run 20
check "provider down: nothing" "$(restarts)" 0

fresh; THROUGH=bad run 4; THROUGH=ok run 1; THROUGH=bad run 4
check "a good minute resets the count" "$(restarts)" 0

fresh; VM_STATUS=stopped THROUGH=bad run 20
check "stopped router is left stopped" "$(restarts)" 0

fresh; VM_LOCK=backup THROUGH=bad run 20
check "locked router (backup) is left alone" "$(restarts)" 0

fresh; echo "100.0 1.0" > "$T/uptime"; THROUGH=bad run 20
check "host just booted: wait" "$(restarts)" 0

echo "$((n-failed))/$n passed"
[ $failed -eq 0 ]
