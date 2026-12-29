#!/bin/sh
# Arch mobile stage. Runs after desktop.sh when the selected desktop is a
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

# Each signed stage runs independently. Keep this mount block identical in
# desktop.sh, mobile.sh and packages.sh so retries work after a reboot.
have() { command -v "$1" >/dev/null 2>&1; }
# Base util-linux binaries can exist without libmount.so.1. Use the
# self-contained applets and detect same-filesystem binds via mountinfo.
mnt() {
	if have busybox; then busybox mount "$@"; else mount "$@"; fi
}
umnt() {
	if have busybox; then busybox umount "$@"; else umount "$@"; fi
}
is_mnt() {
	awk -v path="$1" '$5 == path { found=1; exit } END { exit !found }' /proc/self/mountinfo
}
# pacman's CheckSpace refuses a chroot whose / is not a mount point, and its
# signature/sandbox checks need /proc + /dev visible in the target. Bind the
# target on itself first, then (re)mount the pseudo-filesystems under it.
# Only unwind mounts created by this attempt, children first.
mounted=""
ensure_mount() {
	dest=$1
	shift
	# A self-bind hides earlier child mounts without removing their
	# mountinfo entries. Check the visible tree for child binds.
	if [ "$2" = bind ] && [ "$3" != "$dest" ]; then
		[ "$dest" -ef "$3" ] && return 0
	else
		is_mnt "$dest" && return 0
	fi
	mnt "$@" "$dest" || return 1
	mounted="$dest $mounted"
}
cleanup_mounts() {
	for dest in $mounted; do
		umnt "$dest" 2>/dev/null || umnt -l "$dest" 2>/dev/null || true
	done
}
trap cleanup_mounts EXIT

mount_target() {
	R="$ROOT"
	[ "$R" = "/" ] && return 0
	mkdir -p "$R/proc" "$R/sys" "$R/dev"
	ensure_mount "$R" -o bind "$R" || bp_fail "could not bind-mount $R onto itself"
	ensure_mount "$R/proc" -t proc proc || bp_fail "could not mount /proc in $R"
	ensure_mount "$R/sys" -o bind /sys || bp_fail "could not mount /sys in $R"
	ensure_mount "$R/dev" -o bind /dev || bp_fail "could not mount /dev in $R"
	# Restore the device files referenced by systemd drop-ins without
	# exposing the rest of the base's /run to package scripts.
	if [ -d /run/peacock/device ]; then
		mkdir -p "$R/run/peacock/device" &&
			ensure_mount "$R/run/peacock/device" -o bind /run/peacock/device ||
			bp_fail "could not mount the Peacock device overlay in $R"
	fi
	mkdir -p "$R/dev/pts" "$R/dev/shm" 2>/dev/null || true
	ensure_mount "$R/dev/pts" -o bind /dev/pts 2>/dev/null || true
	ensure_mount "$R/dev/shm" -o bind /dev/shm 2>/dev/null || true
	[ -e "$R/etc/mtab" ] || ln -sf ../proc/self/mounts "$R/etc/mtab" 2>/dev/null || true
	if [ ! -s "$R/etc/resolv.conf" ] && [ -s /etc/resolv.conf ]; then
		cp /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null || true
	fi
}

mount_target
bp_progress 10
pkgs="peacock-mobile-de peacock-mobile-autologin peacock-mobile-lockscreen"

# The native stage owns the repo setup. If the helpers cannot be installed, keep
# going: the desktop still boots, only autologin and the lock helpers are lost.
if run_in_target pacman -S --noconfirm --needed $pkgs; then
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
