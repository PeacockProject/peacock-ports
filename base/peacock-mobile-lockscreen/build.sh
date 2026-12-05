# shellcheck shell=sh
# peacock-mobile-lockscreen — lock-screen dispatcher and idle handler.
#
# peacock-lock        lock the current session (swaylock/loginctl/standalone)
# peacock-mobile-idle start swayidle for Sway sessions
#
# Phosh, Plasma Mobile, and GNOME have built-in lock screens and are driven
# through loginctl. Sway has no locker, so swaylock/gtklock are preferred
# there. The package installs an XDG autostart entry and a Sway config
# drop-in; both are harmless outside Sway because peacock-mobile-idle exits
# unless SWAYSOCK is set.

package() {
set -e

install -d "$pkgdir$FLAVOR_BINDIR"
install -d "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart"
install -d "$pkgdir$FLAVOR_SYSCONFDIR/sway/config.d"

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
		exec swaylock -f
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

cat > "$pkgdir$FLAVOR_BINDIR/peacock-mobile-idle" <<'PEACOCK_EOF'
#!/bin/sh
# peacock-mobile-idle — start swayidle for the current Sway session.
set -u

[ -n "${SWAYSOCK:-}" ] || exit 0
command -v swayidle >/dev/null 2>&1 || exit 0
command -v peacock-lock >/dev/null 2>&1 || exit 0

state="${XDG_RUNTIME_DIR:-/tmp}/peacock-mobile-idle"
if [ -f "$state" ]; then
	pid=$(cat "$state" 2>/dev/null || true)
	if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
		exit 0
	fi
fi

swayidle -w \
	timeout 180 'peacock-lock' \
	timeout 300 'swaymsg "output * dpms off"' \
	resume 'swaymsg "output * dpms on"' \
	before-sleep 'peacock-lock' &
child=$!
printf '%s\n' "$child" > "$state" 2>/dev/null || true
trap 'kill "$child" 2>/dev/null; rm -f "$state"' EXIT INT TERM
wait "$child"
PEACOCK_EOF
chmod 0755 "$pkgdir$FLAVOR_BINDIR/peacock-mobile-idle"

cat > "$pkgdir$FLAVOR_SYSCONFDIR/xdg/autostart/peacock-mobile-idle.desktop" <<'PEACOCK_EOF'
[Desktop Entry]
Type=Application
Name=Peacock Mobile Idle Lock
Comment=Lock the Sway session after inactivity
Exec=peacock-mobile-idle
OnlyShowIn=sway;
NoDisplay=true
PEACOCK_EOF

cat > "$pkgdir$FLAVOR_SYSCONFDIR/sway/config.d/90-peacock-mobile-idle.conf" <<'PEACOCK_EOF'
# Start the PeacockOS idle/lock handler for this session.
exec peacock-mobile-idle
PEACOCK_EOF
}
