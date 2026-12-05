# shellcheck shell=sh
# peacock-mobile-de — select and report the mobile desktop session.
#
# The session itself comes from the distro's phosh, plasma-mobile, gnome, or
# sway package. This helper records the choice in /etc/peacock/mobile.conf
# and resolves the matching session .desktop file, hiding the per-distro
# differences in session names from the autologin and lock helpers.

package() {
set -e

install -d "$pkgdir$FLAVOR_BINDIR"
cat > "$pkgdir$FLAVOR_BINDIR/peacock-mobile-de" <<'PEACOCK_EOF'
#!/bin/sh
# peacock-mobile-de — select and report the mobile desktop session.
set -eu

CONF=${PEACOCK_MOBILE_CONF:-/etc/peacock/mobile.conf}
CONF_DIR=${CONF%/*}
[ "$CONF_DIR" = "$CONF" ] && CONF_DIR=.

usage() {
	cat <<'EOF'
Usage: peacock-mobile-de <command>

Commands:
  list                    list supported desktops and whether they are installed
  current                 print the selected desktop
  set <desktop>           select phosh, plasma-mobile, gnome-mobile, or sway
  session-file [desktop]  print the session .desktop file
  session-name [desktop]  print the session key (file name without .desktop)
  exec [desktop]          execute the desktop session

The selection is stored in /etc/peacock/mobile.conf.
EOF
}

die() { printf 'peacock-mobile-de: %s\n' "$*" >&2; exit 1; }

canonical() {
	case ${1:-} in
		phosh) printf '%s\n' phosh ;;
		plasma|plasma-mobile|plasmamobile|kde) printf '%s\n' plasma-mobile ;;
		gnome|gnome-mobile|gnomemobile) printf '%s\n' gnome-mobile ;;
		sway) printf '%s\n' sway ;;
		*) return 1 ;;
	esac
}

session_candidates() {
	case $1 in
		phosh) printf '%s\n' phosh phosh-mobile ;;
		plasma-mobile) printf '%s\n' plasmamobile plasma-mobile ;;
		gnome-mobile) printf '%s\n' gnome-mobile gnome ;;
		sway) printf '%s\n' sway ;;
	esac
}

find_session() {
	for name in $(session_candidates "$1"); do
		for dir in \
			/usr/share/wayland-sessions \
			/usr/share/xsessions \
			/usr/local/share/wayland-sessions \
			/usr/local/share/xsessions; do
			if [ -f "$dir/$name.desktop" ]; then
				printf '%s\n' "$dir/$name.desktop"
				return 0
			fi
		done
	done
	return 1
}

conf_get() {
	[ -f "$CONF" ] || return 1
	value=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | tail -n 1)
	[ -n "$value" ] || return 1
	case $value in
		\"*\") value=${value#\"}; value=${value%\"} ;;
		\'*\') value=${value#\'}; value=${value%\'} ;;
	esac
	printf '%s\n' "$value"
}

conf_set() {
	key=$1 value=$2
	mkdir -p "$CONF_DIR" || die "cannot create $CONF_DIR"
	tmp="$CONF.tmp.$$"
	if [ -f "$CONF" ]; then
		grep -v "^[[:space:]]*$key[[:space:]]*=" "$CONF" > "$tmp" || true
	else
		: > "$tmp"
	fi
	printf '%s=%s\n' "$key" "$value" >> "$tmp"
	chmod 0644 "$tmp" 2>/dev/null || true
	mv "$tmp" "$CONF" || die "cannot write $CONF"
}

current_de() {
	de=$(conf_get DE || conf_get DESKTOP || true)
	[ -n "$de" ] || return 1
	canonical "$de" 2>/dev/null || printf '%s\n' "$de"
}

resolve_de() {
	if [ $# -ge 1 ]; then
		canonical "$1" || die "unknown desktop: $1 (supported: phosh, plasma-mobile, gnome-mobile, sway)"
	else
		current_de || die "no desktop selected; run: peacock-mobile-de set <desktop>"
	fi
}

cmd_list() {
	current=$(current_de 2>/dev/null || true)
	for de in phosh plasma-mobile gnome-mobile sway; do
		if file=$(find_session "$de" 2>/dev/null); then
			state=installed
		else
			state=missing
			file=
		fi
		if [ "$de" = "$current" ]; then
			marker='*'
		else
			marker=' '
		fi
		printf '%s %-13s %-9s %s\n' "$marker" "$de" "$state" "$file"
	done
}

cmd_set() {
	[ $# -eq 1 ] || die "usage: peacock-mobile-de set <desktop>"
	de=$(canonical "$1") || die "unknown desktop: $1 (supported: phosh, plasma-mobile, gnome-mobile, sway)"
	conf_set DE "$de"
	printf 'selected %s\n' "$de"
	if file=$(find_session "$de" 2>/dev/null); then
		printf 'session: %s\n' "$file"
	else
		printf 'peacock-mobile-de: warning: %s is selected but not installed yet\n' "$de" >&2
	fi
}

cmd_session_file() {
	de=$(resolve_de "$@") || exit 1
	find_session "$de" || die "no session file found for $de; install the desktop package"
}

cmd_session_name() {
	file=$(cmd_session_file "$@") || exit 1
	base=${file##*/}
	printf '%s\n' "${base%.desktop}"
}

cmd_exec() {
	file=$(cmd_session_file "$@") || exit 1
	line=$(sed -n 's/^[[:space:]]*Exec[[:space:]]*=[[:space:]]*//p' "$file" | head -n 1)
	[ -n "$line" ] || die "no Exec= entry in $file"
	# Drop freedesktop field codes; the session command takes no file/URL.
	line=$(printf '%s\n' "$line" | sed 's/%[fFuUdDnNickvm]//g')
	exec /bin/sh -c "$line"
}

cmd=${1:-}
if [ $# -gt 0 ]; then
	shift
fi
case $cmd in
	list|ls) cmd_list ;;
	current|get) current_de || die "no desktop selected" ;;
	set) cmd_set "$@" ;;
	session-file) cmd_session_file "$@" ;;
	session-name) cmd_session_name "$@" ;;
	exec|run) cmd_exec "$@" ;;
	''|-h|--help|help) usage ;;
	*) die "unknown command: $cmd" ;;
esac
PEACOCK_EOF
chmod 0755 "$pkgdir$FLAVOR_BINDIR/peacock-mobile-de"
}
