#!/bin/sh
# Debian mobile stage. Runs after desktop.sh when the selected desktop is a
# mobile session (phosh, plasma-mobile, gnome-mobile, sway). The native stage has
# already added the signed PeacockOS repo + key; this script installs the Peacock
# mobile helpers from it and records the selected session for the autologin and
# lockscreen helpers.
#
# Provided by the runner: $BP_DESKTOP_MOBILE / $BP_DESKTOP_SESSION / $ANS_user,
# $ROOT, run_in_target, bp_log/bp_progress/bp_fail.
set -u

[ "${BP_DESKTOP_MOBILE:-0}" = "1" ] || { bp_log "no mobile desktop selected — skipping the mobile stage"; exit 0; }
de=${BP_DESKTOP_SESSION:-}
[ -n "$de" ] || bp_fail "mobile desktop selected without a session id"

bp_progress 10
pkgs="peacock-mobile-de peacock-mobile-autologin peacock-mobile-lockscreen"

# The native stage owns the repo setup. If the helpers cannot be installed, keep
# going: the desktop still boots, only autologin and the lock helpers are lost.
if run_in_target env DEBIAN_FRONTEND=noninteractive apt-get update &&
	run_in_target env DEBIAN_FRONTEND=noninteractive \
		apt-get install -y --no-install-recommends $pkgs; then
	bp_progress 70
	mkdir -p "$ROOT/etc/peacock"
	{
		printf '%s\n' "# PeacockOS mobile session selection."
		printf 'DE=%s\n' "$de"
		if [ -n "${ANS_user:-}" ]; then
			printf 'USER=%s\n' "$ANS_user"
		fi
		printf '%s\n' "AUTOLOGIN=1"
	} > "$ROOT/etc/peacock/mobile.conf"
	chmod 0644 "$ROOT/etc/peacock/mobile.conf"

	if run_in_target peacock-mobile-de set "$de" >/dev/null 2>&1; then
		bp_log "mobile desktop -> $de"
	else
		bp_log "warning: could not record the mobile desktop"
	fi
	# Apply even when no login manager was chosen: a GNOME package set can pull
	# GDM in, and the helper only writes a config for a DM it finds.
	if run_in_target peacock-mobile-autologin --apply; then
		bp_log "autologin configured for ${ANS_user:-the first user}"
	else
		bp_log "warning: could not configure autologin"
	fi
else
	bp_log "warning: mobile helper packages could not be installed; the desktop still boots, but autologin and lock helpers are unavailable"
fi
bp_progress 100
