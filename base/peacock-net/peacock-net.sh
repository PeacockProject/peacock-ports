#!/bin/sh
# peacock-net — base Wi-Fi connection manager. Subcommands:
#   peacock-net daemon                async connect-on-boot (run by peacock-init)
#   peacock-net stop                  stop the daemon, release wlan0 (flavor handoff)
#   peacock-net scan                  "<signal>\t<security>\t<ssid>" lines -> /tmp/peacock-net-scan
#                                     + stdout. security is open|wep|wpa|wpa2|wpa3.
#   peacock-net connect <ssid> [psk]  "ok <ip>" / "fail <reason>" -> /tmp/peacock-net-status, and
#                                     persists creds to /etc/peacock/network/wpa.conf (save_config)
#   peacock-net status                "<ssid> <ip>" or "disconnected"
#   peacock-net set-country <CC>      persist ISO-3166 alpha-2 regulatory country (5GHz/DFS)
#
# The daemon never blocks boot. It publishes its state to /run/peacock/netd.state
# (phase=starting|no-interface|offline|connecting|online|stopped, plus iface/ssid/ip/pid)
# so the first-boot OOBE can show what is happening. Clock sync is a separate
# package (peacock-ntp) that consumes this state; peacock-net knows nothing
# about time.
#
# Backed by wpa_supplicant + wpa_cli + busybox udhcpc. The wcnss/wcn36xx
# module chain + firmware live on the installed base (device kernel +
# firmware-<codename>).
set -u
NETDIR=/etc/peacock/network
CONF="$NETDIR/wpa.conf"
WPA_CTRL=/var/run/wpa_supplicant
SCAN_OUT="${PEACOCK_NET_SCAN_OUT:-/tmp/peacock-net-scan}"
STATUS_OUT="${PEACOCK_NET_STATUS_OUT:-/tmp/peacock-net-status}"
TAB=$(printf '\t')
RUN_DIR="${PEACOCK_NET_RUN_DIR:-/run/peacock}"
STATE="$RUN_DIR/netd.state"
PIDFILE="$RUN_DIR/netd.pid"
LOCK="$RUN_DIR/netd.lock"
OPLOCK="$RUN_DIR/net.lock"
WAKE="$RUN_DIR/netd.wake"
WIFI_COUNTRY="${PEACOCK_WIFI_COUNTRY:-$(cat "$NETDIR/wifi-country" 2>/dev/null || true)}"
log() { echo "peacock-net: $*" >&2; }

# The base's /usr/bin/flock is a dynamic binary but its glibc loader is not
# installed, so executing it returns ENOENT and the daemon would misread that
# as "already running". busybox is a base dependency and its flock applet is
# the reliable implementation.
BUSYBOX=/usr/bin/busybox
[ -x "$BUSYBOX" ] || BUSYBOX=/bin/busybox
flock() { "$BUSYBOX" flock "$@"; }

WIFI_MODULES_TRIED=0
wifi_present() {
	for d in /sys/class/net/*; do
		{ [ -d "$d/wireless" ] || [ -e "$d/phy80211" ]; } && return 0
	done
	return 1
}
load_wifi_modules() {
	wifi_present && return 0
	[ "$WIFI_MODULES_TRIED" = 1 ] && return 0
	WIFI_MODULES_TRIED=1
	# Self-heal busybox applet symlinks (modprobe/ip/...) in case the install-time helper didn't run.
	[ -x /usr/sbin/peacock-busybox-links ] && /usr/sbin/peacock-busybox-links 2>/dev/null || true
	command -v modprobe >/dev/null 2>&1 || return 0
	[ -d /sys/module/firmware_class/parameters ] && echo /lib/firmware > /sys/module/firmware_class/parameters/path 2>/dev/null || true
	# Full wcnss/wcn36xx stack IN DEPENDENCY ORDER. QRTR (the QMI IPC router) is needed for the wcnss
	# PIL's QMI handle but isn't a symbol dep, so load it explicitly; busybox modprobe won't pull the
	# qcom remoteproc chain either, so list it. The wcnss chip boots async, so wcn36xx (last) can lose
	# the race — reload it once if wlan0 never shows up.
	mods="$(cat "$NETDIR/wifi-modules" 2>/dev/null || true)"
	[ -n "$mods" ] || mods="qrtr qrtr_smd qmi_helpers qcom_common qcom_pil_info qcom_sysmon qcom_wcnss_pil wcnss_ctrl cfg80211 mac80211 wcn36xx"
	log "loading wifi stack"
	for m in $mods; do modprobe "$m" 2>/dev/null || true; done
	i=0; while [ "$i" -lt 10 ] && ! wifi_present; do sleep 1; i=$((i + 1)); done
	wifi_present || { modprobe -r wcn36xx 2>/dev/null; sleep 1; modprobe wcn36xx 2>/dev/null; sleep 3; }
	# The async daemon outlives one attempt: if the radio still isn't up, let
	# the next loop retry the stack instead of latching the failure forever.
	wifi_present || WIFI_MODULES_TRIED=0
	return 0
}
detect_iface() {
	[ -n "${PEACOCK_NET_IFACE:-}" ] && { echo "$PEACOCK_NET_IFACE"; return 0; }
	load_wifi_modules
	for d in /sys/class/net/*; do
		[ -e "$d" ] || continue
		n=$(basename "$d")
		if [ -d "$d/wireless" ] || [ -e "$d/phy80211" ]; then echo "$n"; return 0; fi
		case "$n" in wlan*|wlp*) echo "$n"; return 0 ;; esac
	done
	return 1
}
# Interface probe that never loads modules or waits — used on the stop/handoff path.
detect_iface_quick() {
	for d in /sys/class/net/*; do
		[ -e "$d" ] || continue
		n=$(basename "$d")
		if [ -d "$d/wireless" ] || [ -e "$d/phy80211" ]; then echo "$n"; return 0; fi
		case "$n" in wlan*|wlp*) echo "$n"; return 0 ;; esac
	done
	return 1
}
iface_up() { ip link set "$1" up 2>/dev/null || ifconfig "$1" up 2>/dev/null || true; }
# Optional per-device MAC policy. Some boards (daisy's wcn36xx) have no DT
# local-mac-address, so mac80211 leaves the interface at 00:00:00:00:00:00 and
# IFF_UP fails with EADDRNOTAVAIL. A device package may ship
# /usr/lib/peacock/wifi-mac <iface> to apply a real/stably-derived address
# before the interface is brought up. Must be idempotent; never fatal.
apply_device_mac() {
	[ -x /usr/lib/peacock/wifi-mac ] || return 0
	/usr/lib/peacock/wifi-mac "$1" >/dev/null 2>&1 || true
}
ipof() { ip -4 addr show "$1" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1; }
wpa_state() { wpa_cli -i "$1" status 2>/dev/null | sed -n 's/^wpa_state=//p'; }
wpa_ssid() { wpa_cli -i "$1" status 2>/dev/null | sed -n 's/^ssid=//p'; }
dhcp() {
	busybox udhcpc -i "$1" -s /usr/share/udhcpc/default.script -n -q -t 8 -T 2 >/dev/null 2>&1 \
		|| udhcpc -i "$1" -s /usr/share/udhcpc/default.script -n -q >/dev/null 2>&1 || true
}
# Ensure a wpa_supplicant control instance is up on $1, creating a minimal config (ctrl_interface +
# update_config so wpa_cli can add/save networks) if none exists yet.
ensure_wpa() {
	iface="$1"; apply_device_mac "$iface"; iface_up "$iface"
	if ! wpa_cli -i "$iface" status >/dev/null 2>&1; then
		mkdir -p "$WPA_CTRL" "$NETDIR"
		if [ ! -f "$CONF" ]; then
			printf 'ctrl_interface=%s\nupdate_config=1\n' "$WPA_CTRL" >"$CONF"
			[ -n "$WIFI_COUNTRY" ] && printf 'country=%s\n' "$WIFI_COUNTRY" >>"$CONF"
		fi
		wpa_supplicant -B -i "$iface" -c "$CONF" -Dnl80211 >/dev/null 2>&1
		i=0; while [ "$i" -lt 10 ]; do wpa_cli -i "$iface" status >/dev/null 2>&1 && break; i=$((i + 1)); sleep 1; done
		wpa_cli -i "$iface" status >/dev/null 2>&1 || return 1
	fi
	[ -n "$WIFI_COUNTRY" ] && wpa_cli -i "$iface" set country "$WIFI_COUNTRY" >/dev/null 2>&1
	return 0
}

# ---- daemon state ---------------------------------------------------------
uptime_secs() { cut -d. -f1 /proc/uptime 2>/dev/null || echo 0; }
# publish atomically replaces the state file so the OOBE never reads a torn line.
publish() {
	mkdir -p "$RUN_DIR" 2>/dev/null || true
	now=$(date +%s 2>/dev/null || echo 0)
	up=$(uptime_secs)
	tmp="$STATE.tmp.$$"
	{
		printf 'pid=%s\n' "$$"
		printf 'phase=%s\n' "${CUR_PHASE:-starting}"
		printf 'iface=%s\n' "${CUR_IFACE:-}"
		printf 'ssid=%s\n' "${CUR_SSID:-}"
		printf 'ip=%s\n' "${CUR_IP:-}"
		printf 'epoch=%s\n' "$now"
		printf 'uptime=%s\n' "$up"
		printf 'updated=%s\n' "$now"
	} >"$tmp" 2>/dev/null && mv -f "$tmp" "$STATE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
}
# Serialize supplicant/DHCP work between the daemon and OOBE scan/connect.
lock_ops() {
	mkdir -p "$RUN_DIR" 2>/dev/null || true
	exec 8>"$OPLOCK" 2>/dev/null || true
	flock -w 30 8 2>/dev/null || true
}
unlock_ops() { flock -u 8 2>/dev/null || true; }
# Run one of the UI subcommands under the same lock, in a subshell so every
# return path releases it (the lock fd closes when the subshell exits).
with_oplock() {
	mkdir -p "$RUN_DIR" 2>/dev/null || true
	( flock -w 30 8 2>/dev/null || true; "$@" ) 8>"$OPLOCK"
}
# Sleep in one-second slices so SIGTERM and an OOBE connect wake it promptly.
sleep_retry() {
	n=$1
	while [ "$n" -gt 0 ] && [ "${DAEMON_STOP:-0}" = 0 ]; do
		if [ -e "$WAKE" ]; then rm -f "$WAKE"; break; fi
		sleep 1
		n=$((n - 1))
	done
}

cmd_scan() {
	: >"$SCAN_OUT"
	iface=$(detect_iface) || { log "no wifi interface"; return 1; }
	ensure_wpa "$iface" || { log "wpa_supplicant not ready"; return 1; }
	wpa_cli -i "$iface" scan >/dev/null 2>&1; sleep 3
	# scan_results columns: bssid / freq / signal / flags / ssid(rest). Emit
	# signal<TAB>security<TAB>ssid, keep the strongest BSSID per SSID, and sort
	# strongest first. The GUI treats lines without tabs as plain SSID fallback.
	wpa_cli -i "$iface" scan_results 2>/dev/null \
		| awk 'NR > 1 && NF >= 4 {
			sig = $3 + 0
			flags = $4
			s = $5
			for (i = 6; i <= NF; i++) s = s " " $i
			sub(/\r$/, "", s)
			if (s == "") next
			sec = "open"
			if (flags ~ /WPA3/) sec = "wpa3"
			else if (flags ~ /WPA2/) sec = "wpa2"
			else if (flags ~ /WPA/) sec = "wpa"
			else if (flags ~ /WEP/) sec = "wep"
			if (!(s in best) || sig > best[s]) { best[s] = sig; secs[s] = sec }
		}
		END { for (s in best) printf "%d\t%s\t%s\n", best[s], secs[s], s }' \
		| sort -t "$TAB" -k1,1nr -k3,3 >"$SCAN_OUT"
	cat "$SCAN_OUT"
}
cmd_connect() {
	ssid="$1"; psk="${2:-}"; : >"$STATUS_OUT"
	iface=$(detect_iface) || { echo "fail no-interface" >"$STATUS_OUT"; return 1; }
	ensure_wpa "$iface" || { echo "fail wpa-init" >"$STATUS_OUT"; return 1; }
	for id in $(wpa_cli -i "$iface" list_networks 2>/dev/null | awk 'NR>1{print $1}'); do
		wpa_cli -i "$iface" remove_network "$id" >/dev/null 2>&1
	done
	id=$(wpa_cli -i "$iface" add_network 2>/dev/null | tail -1)
	wpa_cli -i "$iface" set_network "$id" ssid "\"$ssid\"" >/dev/null 2>&1
	if [ -n "$psk" ]; then wpa_cli -i "$iface" set_network "$id" psk "\"$psk\"" >/dev/null 2>&1
	else wpa_cli -i "$iface" set_network "$id" key_mgmt NONE >/dev/null 2>&1; fi
	wpa_cli -i "$iface" enable_network "$id" >/dev/null 2>&1
	i=0; while [ "$i" -lt 25 ]; do
		st=$(wpa_state "$iface")
		[ "$st" = "COMPLETED" ] && break; i=$((i + 1)); sleep 1
	done
	[ "${st:-}" = "COMPLETED" ] || { echo "fail auth" >"$STATUS_OUT"; log "association failed"; return 1; }
	dhcp "$iface"
	ip=$(ipof "$iface")
	if [ -n "$ip" ]; then
		# update_config=1 makes save_config persist the ssid/psk into CONF for connect-on-boot.
		wpa_cli -i "$iface" save_config >/dev/null 2>&1 || true
		echo "ok $ip" >"$STATUS_OUT"; log "connected $ip"
		# Let the daemon pick up the new association immediately.
		[ -d "$RUN_DIR" ] && : >"$WAKE" 2>/dev/null || true
		return 0
	fi
	# Associated but no lease: on a 5GHz/DFS channel with no regulatory country the radio can't TX.
	# Signal the UI (distinct status + rc 2) to prompt for the region rather than blame the password.
	freq=$(wpa_cli -i "$iface" status 2>/dev/null | sed -n 's/^freq=//p')
	if [ -z "$WIFI_COUNTRY" ] && [ "${freq:-0}" -ge 5000 ] 2>/dev/null; then
		echo "fail need-country" >"$STATUS_OUT"; log "dhcp failed on 5GHz, no country set"; return 2
	fi
	echo "fail dhcp" >"$STATUS_OUT"; log "dhcp failed"; return 1
}
cmd_status() {
	iface=$(detect_iface) || { echo "disconnected"; return 0; }
	ssid=$(wpa_ssid "$iface")
	ip=$(ipof "$iface")
	{ [ -n "$ssid" ] && [ -n "$ip" ]; } && echo "$ssid $ip" || echo "disconnected"
}
cmd_set_country() {
	cc="$1"; case "$cc" in [A-Za-z][A-Za-z]) ;; *) log "invalid country: $cc"; return 2 ;; esac
	cc=$(printf '%s' "$cc" | tr 'a-z' 'A-Z'); mkdir -p "$NETDIR"
	printf '%s\n' "$cc" >"$NETDIR/wifi-country"; WIFI_COUNTRY="$cc"
	iface=$(detect_iface 2>/dev/null) && wpa_cli -i "$iface" set country "$cc" >/dev/null 2>&1
	[ -d "$RUN_DIR" ] && : >"$WAKE" 2>/dev/null || true
	echo "$cc"
}

# Legacy one-shot connect-on-boot (older peacock-init calls `peacock-net` with
# no args and waits for it). New peacock-init uses `daemon` so boot never blocks.
cmd_up() {
	[ -f "$CONF" ] || exit 0
	iface=$(detect_iface) || { log "no Wi-Fi interface"; exit 0; }
	ensure_wpa "$iface" || exit 0
	i=0; while [ "$i" -lt 20 ]; do
		st=$(wpa_state "$iface")
		[ "$st" = "COMPLETED" ] && break; i=$((i + 1)); sleep 1
	done
	dhcp "$iface"
	ip=$(ipof "$iface")
	[ -n "$ip" ] && log "connected $ip" || log "associated but no IP (continuing)"
	exit 0
}

# ---- async daemon ---------------------------------------------------------
daemon_cleanup() {
	trap - TERM INT
	if [ -n "${CUR_IFACE:-}" ]; then
		wpa_cli -i "$CUR_IFACE" terminate >/dev/null 2>&1 || true
		ip addr flush dev "$CUR_IFACE" >/dev/null 2>&1 || true
	fi
	CUR_PHASE=stopped; CUR_SSID=""; CUR_IP=""
	publish
	rm -f "$PIDFILE"
	log "daemon stopped"
}
cmd_daemon() {
	mkdir -p "$RUN_DIR" "$NETDIR" 2>/dev/null || true
	exec 9>"$LOCK" 2>/dev/null || exit 0
	if ! flock -n 9 2>/dev/null; then log "daemon already running"; exit 0; fi
	echo $$ >"$PIDFILE"
	DAEMON_STOP=0
	trap 'DAEMON_STOP=1' TERM INT
	CUR_PHASE=starting; CUR_IFACE=""; CUR_SSID=""; CUR_IP=""
	last_dhcp=0
	publish
	log "daemon started (pid $$)"

	while [ "$DAEMON_STOP" = 0 ]; do
		iface=$(detect_iface) || {
			CUR_PHASE=no-interface; CUR_IFACE=""; CUR_SSID=""; CUR_IP=""
			publish; sleep_retry 5; continue
		}
		CUR_IFACE=$iface
		# One locked probe: supplicant, association, DHCP. The OOBE's connect
		# takes the same lock, so the two never reconfigure wlan0 at once.
		lock_ops
		wpa_ok=0; ok=0; st=""; ip=""; did_dhcp=0
		if ensure_wpa "$iface"; then
			wpa_ok=1
			st=$(wpa_state "$iface")
			if [ "$st" = "COMPLETED" ]; then
				ip=$(ipof "$iface")
				if [ -z "$ip" ]; then dhcp "$iface"; did_dhcp=1; ip=$(ipof "$iface"); fi
				[ -n "$ip" ] && ok=1
			fi
		fi
		unlock_ops

		if [ "$ok" = 0 ]; then
			CUR_SSID=$(wpa_ssid "$iface")
			CUR_IP=""
			if [ "$wpa_ok" = 0 ]; then
				CUR_PHASE=offline
			elif [ "$st" = "COMPLETED" ]; then
				CUR_PHASE=connecting
			elif [ -f "$CONF" ] && grep -q '^network=' "$CONF" 2>/dev/null; then
				CUR_PHASE=connecting
			else
				CUR_PHASE=offline
			fi
			publish; sleep_retry 3; continue
		fi

		CUR_SSID=$(wpa_ssid "$iface"); CUR_IP=$ip
		[ "$CUR_PHASE" != online ] && log "online $CUR_SSID $CUR_IP"
		CUR_PHASE=online
		publish

		# udhcpc is one-shot (-q); renew before the lease expires so a
		# long-running flavor keeps its address.
		up=$(uptime_secs)
		[ "$did_dhcp" = 1 ] || [ "$last_dhcp" = 0 ] && last_dhcp=$up
		if [ $((up - last_dhcp)) -ge 1800 ]; then
			lock_ops
			dhcp "$iface"
			newip=$(ipof "$iface")
			unlock_ops
			last_dhcp=$up
			if [ -n "$newip" ]; then CUR_IP=$newip; ip=$newip; publish; fi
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
	rm -f "$PIDFILE" "$WAKE"
	# Release the radio even if the daemon died before its own cleanup.
	iface=$(detect_iface_quick 2>/dev/null) || iface=""
	if [ -n "${iface:-}" ]; then
		wpa_cli -i "$iface" terminate >/dev/null 2>&1 || true
		ip addr flush dev "$iface" >/dev/null 2>&1 || true
	fi
	rm -f "$STATE"
	return 0
}

case "${1:-}" in
	prepare)     iface=$(detect_iface) || exit 1; apply_device_mac "$iface" ;;
	daemon)      cmd_daemon ;;
	stop)        cmd_stop ;;
	scan)        with_oplock cmd_scan ;;
	connect)     shift; [ $# -ge 1 ] || { log "connect needs <ssid>"; exit 2; }; with_oplock cmd_connect "$@" ;;
	status)      cmd_status ;;
	set-country) shift; [ $# -ge 1 ] || { log "set-country needs <CC>"; exit 2; }; cmd_set_country "$1" ;;
	"")          cmd_up ;;
	*)           echo "usage: peacock-net [prepare | daemon | stop | scan | connect <ssid> [psk] | status | set-country <CC>]" >&2; exit 2 ;;
esac
