#!/bin/sh
# Only fixed package names can reach the package manager.
set -u
set --
if [ -n "${BP_DESKTOP_ID:-}" ] && [ "$BP_DESKTOP_ID" != none ]; then
    terminal=xfce4-terminal
    files=thunar
    browser=firefox
    editor=mousepad
    case "$BP_DESKTOP_ID" in
        phosh|gnome|gnome-mobile) terminal=gnome-console; files=nautilus; browser=epiphany; editor=gnome-text-editor ;;
        plasma-mobile) terminal=qmlkonsole; files=dolphin; browser=angelfish ;;
        kde-plasma) terminal=konsole; files=dolphin ;;
    esac
    [ "${ANS_pkg_terminal:-false}" = true ] && set -- "$@" "$terminal"
    [ "${ANS_pkg_files:-false}" = true ] && set -- "$@" "$files"
    [ "${ANS_pkg_browser:-false}" = true ] && set -- "$@" "$browser"
    [ "${ANS_pkg_editor:-false}" = true ] && set -- "$@" "$editor"
    case "$BP_DESKTOP_ID" in
        plasma-mobile|kde-plasma)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" gnome-calls chatty gnome-contacts kamoso koko
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" kalk kclock
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" elisa haruna krecorder gst-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" merkuro okular ark marknote kate
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" spectacle discover plasma-systemmonitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" kweather marble
            ;;
        *)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" gnome-calls chatty gnome-contacts snapshot loupe
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" gnome-calculator gnome-clocks
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" gnome-music totem gnome-sound-recorder gst-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" gnome-calendar papers file-roller gnome-notes gnome-text-editor
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" gnome-screenshot gnome-software gnome-system-monitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" gnome-weather gnome-maps
            ;;
    esac
fi
[ "${ANS_pkg_devtools:-false}" = true ] && set -- "$@" git htop
[ "$#" -gt 0 ] || { bp_log "No extra packages selected"; exit 0; }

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

# The stock Arch Linux ARM HTTP redirector can loop until pacman gives up.
# Replace only its active entry, preserving local mirrors and signing policy.
mirrorlist="$ROOT/etc/pacman.d/mirrorlist"
redirector='^[[:space:]]*Server[[:space:]]*=[[:space:]]*https\{0,1\}://mirror\.archlinuxarm\.org/'
if [ -f "$mirrorlist" ] && grep -q "$redirector" "$mirrorlist"; then
	bp_log "Using direct Arch Linux ARM HTTPS mirrors"
	sed -i '\|'"$redirector"'|c\
Server = https://de3.mirror.archlinuxarm.org/$arch/$repo\
Server = https://mi.us.mirror.archlinuxarm.org/$arch/$repo\
Server = https://ca.us.mirror.archlinuxarm.org/$arch/$repo' "$mirrorlist" ||
		bp_fail "Could not update the Arch Linux ARM mirror list"
fi

bp_log "Installing $*"
bp_progress 10
mode=-S
# Console installs have no previous sync. Keep Arch upgrades atomic.
[ -n "${BP_DESKTOP_ID:-}" ] || mode=-Syu
run_in_target pacman "$mode" --needed --noconfirm "$@" || bp_fail "Could not install selected packages. Check the network or change your selection."
bp_progress 100
