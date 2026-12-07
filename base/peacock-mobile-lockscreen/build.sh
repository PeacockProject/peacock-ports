# shellcheck shell=sh
# peacock-mobile-lockscreen — lock-screen dispatcher and idle handler.
#
# peacock-lock        lock the current session (swaylock/loginctl/standalone)
# peacock-mobile-idle start swayidle for Sway sessions (screen blanking only)
# peacock-osk         control wvkbd, the Sway on-screen keyboard
#
# Phosh, Plasma Mobile, and GNOME have built-in lock screens and are driven
# through loginctl. Sway has no locker, so swaylock/gtklock are preferred
# there. The package installs an XDG autostart entry and Sway config
# drop-ins; both are harmless outside Sway because the helpers exit unless
# SWAYSOCK is set.
#
# A short power-key press locks the session instead of powering off:
# logind ignores the key (this package ships a logind drop-in) and the Sway
# drop-in binds XF86PowerOff to peacock-lock. The drop-in maps a long press
# to poweroff, so a hard poweroff remains available while locked.
#
# Idle auto-lock stays off for now: swaylock uses ext-session-lock-v1, which
# renders above any wvkbd layer surface, so a touch-only device could not
# unlock itself. Keep the idle helper to blank the panel; power-key locking
# is explicit and recoverable over the debug link. Revisit when a touch
# locker (for example sxmo_swaylock or gtklock-virtkb) is packaged.

package() {
set -e

install -d "$pkgdir$FLAVOR_BINDIR"
install -d "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart"
install -d "$pkgdir$FLAVOR_SYSCONFDIR/sway/config.d"
install -d "$pkgdir$FLAVOR_SYSCONFDIR/systemd/logind.conf.d"

cat > "$pkgdir$FLAVOR_BINDIR/peacock-lock" <<'PEACOCK_EOF'
#!/bin/sh
# peacock-lock — lock the current graphical session.
#
# Preference order:
#   1. swaylock/gtklock under Sway (Sway has no built-in locker)
#   2. loginctl lock-session (phosh, Plasma, GNOME lock themselves)
#   3. a standalone locker: gtklock, i3lock, xsecurelock, physlock

set -u

have_cmd() {
	command -v "$1" >/dev/null 2>&1 && return 0
	for dir in /usr/bin /usr/sbin /bin /sbin /usr/local/bin /usr/local/sbin; do
		[ -x "$dir/$1" ] && return 0
	done
	return 1
}

if [ -n "${SWAYSOCK:-}" ]; then
	if have_cmd swaylock; then
		# Solid black instead of swaylock's default white: the old white
		# background looked like a crash on the daisy panel.
		exec swaylock -f -c 000000
	fi
	if have_cmd gtklock; then
		exec gtklock
	fi
fi

if have_cmd loginctl; then
	if [ -n "${XDG_SESSION_ID:-}" ]; then
		loginctl lock-session "$XDG_SESSION_ID" && exit 0
	else
		loginctl lock-session && exit 0
	fi
fi

for locker in gtklock i3lock xsecurelock physlock; do
	if have_cmd "$locker"; then
		case $locker in
			gtklock) exec gtklock ;;
			i3lock) exec i3lock -n ;;
			xsecurelock) exec xsecurelock ;;
			physlock) exec physlock ;;
		esac
	fi
done

printf 'peacock-lock: no screen locker available\n' >&2
exit 1
PEACOCK_EOF
chmod 0755 "$pkgdir$FLAVOR_BINDIR/peacock-lock"

cat > "$pkgdir$FLAVOR_BINDIR/peacock-osk" <<'PEACOCK_EOF'
#!/bin/sh
# peacock-osk — control the wvkbd on-screen keyboard in a Sway session.
#
# Usage: peacock-osk [start|show|hide|toggle]
# wvkbd uses SIGUSR1 to hide, SIGUSR2 to show, and SIGRTMIN to toggle.
set -u

[ -n "${SWAYSOCK:-}" ] || exit 0
command -v pgrep >/dev/null 2>&1 && command -v pkill >/dev/null 2>&1 || exit 0

bin=wvkbd-mobintl
command -v "$bin" >/dev/null 2>&1 || exit 0

running() {
	pgrep -x "$bin" >/dev/null 2>&1
}

case "${1:-toggle}" in
	start)
		if ! running; then
			"$bin" --hidden >/dev/null 2>&1 &
		fi
		;;
	show)
		running && pkill -USR2 -x "$bin" 2>/dev/null || true
		;;
	hide)
		running && pkill -USR1 -x "$bin" 2>/dev/null || true
		;;
	toggle)
		if running; then
			pkill -RTMIN -x "$bin" 2>/dev/null || true
		else
			"$bin" >/dev/null 2>&1 &
		fi
		;;
	*)
		echo "usage: peacock-osk [start|show|hide|toggle]" >&2
		exit 2
		;;
esac
PEACOCK_EOF
chmod 0755 "$pkgdir$FLAVOR_BINDIR/peacock-osk"

cat > "$pkgdir$FLAVOR_BINDIR/peacock-mobile-idle" <<'PEACOCK_EOF'
#!/bin/sh
# peacock-mobile-idle — blank the Sway session after inactivity.
#
# Auto-lock is intentionally not enabled: swaylock uses
# ext-session-lock-v1, which renders above wvkbd, so a touch-only device
# could not unlock. The power key locks explicitly until a touch-friendly
# locker is packaged.
set -u

[ -n "${SWAYSOCK:-}" ] || exit 0
command -v swayidle >/dev/null 2>&1 || exit 0

state="${XDG_RUNTIME_DIR:-/tmp}/peacock-mobile-idle"
if [ -f "$state" ]; then
	pid=$(cat "$state" 2>/dev/null || true)
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		exit 0
	fi
fi

swayidle -w \
	timeout 300 'swaymsg "output * dpms off"' \
	resume 'swaymsg "output * dpms on"' &
child=$!
printf '%s\n' "$child" > "$state" 2>/dev/null || true
trap 'kill "$child" 2>/dev/null; rm -f "$state"' EXIT INT TERM
wait "$child"
PEACOCK_EOF
chmod 0755 "$pkgdir$FLAVOR_BINDIR/peacock-mobile-idle"

cat > "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart/peacock-mobile-idle.desktop" <<'PEACOCK_EOF'
[Desktop Entry]
Type=Application
Name=Peacock Mobile Idle
Comment=Blank the Sway panel after inactivity
Exec=peacock-mobile-idle
OnlyShowIn=sway;
NoDisplay=true
PEACOCK_EOF

cat > "$pkgdir$FLAVOR_SYSCONFDIR/sway/config.d/90-peacock-mobile-idle.conf" <<'PEACOCK_EOF'
# Start the PeacockOS idle/screen-blanking handler for this session.
exec peacock-mobile-idle
PEACOCK_EOF

cat > "$pkgdir$FLAVOR_SYSCONFDIR/sway/config.d/91-peacock-power-key.conf" <<'PEACOCK_EOF'
# PeacockOS: a short power-key press locks the session. logind ignores the
# key (see /etc/systemd/logind.conf.d/10-peacock-power-key.conf); a long
# press is mapped to a hard poweroff.
bindsym XF86PowerOff exec peacock-lock

# Toggle the wvkbd on-screen keyboard when Sway installed it.
bindsym $mod+Shift+k exec peacock-osk toggle
PEACOCK_EOF

cat > "$pkgdir$FLAVOR_SYSCONFDIR/systemd/logind.conf.d/10-peacock-power-key.conf" <<'PEACOCK_EOF'
# PeacockOS: let the graphical session handle a short power-key press.
# Sway binds XF86PowerOff to peacock-lock; desktops with their own power-key
# inhibitor (Phosh, Plasma, GNOME) keep their native behavior. A long press
# stays a hard poweroff, which is the recovery path on a locked touchscreen.
[Login]
HandlePowerKey=ignore
HandlePowerKeyLongPress=poweroff
PEACOCK_EOF
}
