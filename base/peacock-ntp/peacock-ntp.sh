#!/bin/sh
# peacock-ntp — base clock daemon. NTP is the only time source: the PM8953
# PMIC RTC is read-only at the SPMI level, so there is nothing to write back.
#
# Subcommands:
#   peacock-ntp daemon   async NTP loop; waits for peacock-net to report online
#   peacock-ntp stop     stop the daemon and clear its state
#   peacock-ntp sync     one-shot sync ("synced <epoch>" or "failed")
#   peacock-ntp status   print the current state file lines
#
# peacock-ntp depends on peacock-net: it reads /run/peacock/netd.state and only
# syncs once phase=online. If peacock-net is not running (for example after a
# flavor with its own Wi-Fi manager has taken over), a real IPv4 default route
# on a non-USB link is accepted instead. The daemon publishes its own state to
# /run/peacock/timed.state (state=starting|waiting|syncing|synced|failed|
# stopped, plus epoch/updated) so the first-boot OOBE can gate its TLS
# blueprint fetch on a valid clock.
set -u
RUN_DIR=/run/peacock
NETD_STATE="$RUN_DIR/netd.state"
STATE="$RUN_DIR/timed.state"
PIDFILE="$RUN_DIR/timed.pid"
LOCK="$RUN_DIR/timed.lock"
CLOCK_FLOOR=1704067200 # 2024-01-01 UTC
log() { echo "peacock-ntp: $*" >&2; }

# The base's /usr/bin/flock is a dynamic binary but its glibc loader is not
# installed, so executing it returns ENOENT and the daemon would misread that
# as "already running". busybox is a base dependency and its flock applet is
# the reliable implementation.
BUSYBOX=/usr/bin/busybox
[ -x "$BUSYBOX" ] || BUSYBOX=/bin/busybox
flock() { "$BUSYBOX" flock "$@"; }

uptime_secs() { cut -d. -f1 /proc/uptime 2>/dev/null || echo 0; }
now_secs() { date +%s 2>/dev/null || echo 0; }
time_valid() { [ "$(now_secs)" -ge "$CLOCK_FLOOR" ] 2>/dev/null; }
state_get() { [ -f "$NETD_STATE" ] && sed -n "s/^$1=//p" "$NETD_STATE" 2>/dev/null | tail -n 1; }

# A real IPv4 default route via a non-USB, non-loopback link. Mirrors the
# OOBE's check: the RNDIS debug gadget must not count as internet.
route_online() {
	[ -r /proc/net/route ] || return 1
	while read -r iface dest gw flags rest; do
		[ "$dest" = "00000000" ] || continue
		case "$iface" in usb*|rndis*|lo) continue ;; esac
		# Flags is hex; RTF_UP|RTF_GATEWAY == 0x3.
		[ $((0x$flags & 3)) -eq 3 ] && return 0
	done < /proc/net/route
	return 1
}

# Prefer the peacock-net state file; fall back to the route table when
# peacock-net is not running (flavor-owned network, recovery, manual tests).
net_online() {
	if [ -f "$NETD_STATE" ] && [ "$(state_get phase)" = online ]; then
		return 0
	fi
	route_online
}

# publish atomically replaces the state file so the OOBE never reads a torn line.
publish() {
	mkdir -p "$RUN_DIR" 2>/dev/null || true
	now=$(now_secs)
	up=$(uptime_secs)
	tmp="$STATE.tmp.$$"
	{
		printf 'pid=%s\n' "$$"
		printf 'state=%s\n' "${CUR_STATE:-starting}"
		printf 'epoch=%s\n' "$now"
		printf 'uptime=%s\n' "$up"
		printf 'updated=%s\n' "$now"
	} >"$tmp" 2>/dev/null && mv -f "$tmp" "$STATE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
}

# Prefer names; keep anycast IPs as a fallback for a resolver hiccup. -q sets
# the clock and quits.
ntp_sync() {
	timeout 25 ntpd -q -p pool.ntp.org -p time.cloudflare.com >/dev/null 2>&1 || true
	time_valid && return 0
	timeout 15 ntpd -q -p 162.159.200.1 -p 216.239.35.0 >/dev/null 2>&1 || true
	time_valid
}

# Sleep in one-second slices so SIGTERM is honoured promptly.
sleep_retry() {
	n=$1
	while [ "$n" -gt 0 ] && [ "${DAEMON_STOP:-0}" = 0 ]; do
		sleep 1
		n=$((n - 1))
	done
}

cmd_sync() {
	if ntp_sync; then
		echo "synced $(now_secs)"
		return 0
	fi
	echo "failed"
	return 1
}

cmd_status() {
	if [ -f "$STATE" ]; then
		sed -n 's/^state=/state=/p; s/^epoch=/epoch=/p' "$STATE"
	else
		echo "state=stopped"
	fi
}

daemon_cleanup() {
	trap - TERM INT
	CUR_STATE=stopped
	publish
	rm -f "$PIDFILE"
	log "daemon stopped"
}

cmd_daemon() {
	mkdir -p "$RUN_DIR" 2>/dev/null || true
	exec 9>"$LOCK" 2>/dev/null || exit 0
	if ! flock -n 9 2>/dev/null; then log "daemon already running"; exit 0; fi
	echo $$ >"$PIDFILE"
	DAEMON_STOP=0
	trap 'DAEMON_STOP=1' TERM INT
	CUR_STATE=starting
	last_ntp=0
	time_valid && CUR_STATE=synced
	publish
	log "daemon started (pid $$)"

	while [ "$DAEMON_STOP" = 0 ]; do
		if ! net_online; then
			if [ "$CUR_STATE" != waiting ]; then
				CUR_STATE=waiting
				publish
			fi
			sleep_retry 3
			continue
		fi

		# Clock: NTP is the source of truth. Retry every ~30s until valid, then
		# re-sync hourly to bound drift (there is no writable RTC).
		up=$(uptime_secs)
		if ! time_valid; then
			if [ "$CUR_STATE" != failed ] || [ $((up - last_ntp)) -ge 30 ]; then
				CUR_STATE=syncing
				publish
				if ntp_sync; then
					CUR_STATE=synced
					log "clock synced via NTP"
				else
					CUR_STATE=failed
					log "NTP sync failed (will retry)"
				fi
				last_ntp=$up
				publish
			fi
		elif [ "$CUR_STATE" != synced ]; then
			# The clock became valid without this daemon's own sync (RTC read,
			# the flavor's time service, or a publish that raced the clock
			# jump). Reflect reality instead of leaving a stale failed state.
			CUR_STATE=synced
			publish
			log "clock is valid; state updated to synced"
		elif [ $((up - last_ntp)) -ge 3600 ]; then
			ntp_sync >/dev/null 2>&1 || true
			last_ntp=$up
		fi
		sleep_retry 10
	done
	daemon_cleanup
}

cmd_stop() {
	pid=$(cat "$PIDFILE" 2>/dev/null || true)
	if [ -n "${pid:-}" ] && kill -0 "$pid" 2>/dev/null; then
		log "stopping daemon (pid $pid)"
		kill -TERM "$pid" 2>/dev/null || true
		i=0
		while [ "$i" -lt 50 ] && kill -0 "$pid" 2>/dev/null; do
			sleep 0.1 2>/dev/null || sleep 1
			i=$((i + 1))
		done
		kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
	fi
	rm -f "$PIDFILE" "$STATE"
	return 0
}

case "${1:-}" in
	daemon) cmd_daemon ;;
	stop) cmd_stop ;;
	sync) cmd_sync ;;
	status) cmd_status ;;
	*) echo "usage: peacock-ntp [daemon | stop | sync | status]" >&2; exit 2 ;;
esac
