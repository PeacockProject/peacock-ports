#!/bin/sh
# Only fixed package names can reach the package manager.
set -u
set --
if [ -n "${BP_DESKTOP_ID:-}" ] && [ "$BP_DESKTOP_ID" != none ]; then
    terminal=xfce4-terminal
    files=thunar
    browser=MozillaFirefox
    editor=mousepad
    case "$BP_DESKTOP_ID" in
        phosh|gnome|gnome-mobile) terminal=gnome-console; files=nautilus; browser=epiphany; editor=gnome-text-editor ;;
        plasma-mobile) terminal=qmlkonsole; files=dolphin; browser=angelfish ;;
        kde-plasma) terminal=konsole; files=dolphin ;;
    esac
    # Only Phosh setup enables the PinePhone repository that ships Chatty.
    if [ "$BP_DESKTOP_ID" = phosh ] && [ "${ANS_pkg_sms:-false}" = true ]; then
        set -- "$@" chatty
    fi
    [ "${ANS_pkg_terminal:-false}" = true ] && set -- "$@" "$terminal"
    [ "${ANS_pkg_files:-false}" = true ] && set -- "$@" "$files"
    [ "${ANS_pkg_browser:-false}" = true ] && set -- "$@" "$browser"
    [ "${ANS_pkg_editor:-false}" = true ] && set -- "$@" "$editor"
    [ "${ANS_pkg_wallpaper:-false}" = true ] && set -- "$@" peacock-wallpapers-opensuse
    case "$BP_DESKTOP_ID" in
        plasma-mobile|kde-plasma)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" calls plasma-phonebook kamoso koko
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" kalk kclock
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" elisa haruna krecorder gstreamer-plugins-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" merkuro okular ark marknote kwrite
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" spectacle discover6 plasma6-systemmonitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" kweather marble
            ;;
        *)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" calls gnome-contacts snapshot loupe
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" gnome-calculator gnome-clocks
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" gnome-music totem krecorder gstreamer-plugins-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" gnome-calendar papers file-roller bijiben gnome-text-editor
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" gnome-screenshot gnome-software gnome-system-monitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" gnome-weather gnome-maps
            ;;
    esac
fi
[ "${ANS_pkg_devtools:-false}" = true ] && set -- "$@" git htop
[ "$#" -gt 0 ] || { bp_log "No extra packages selected"; exit 0; }

bp_log "Installing $*"
bp_progress 10
BB=/usr/bin/busybox
[ -x "$BB" ] || BB=/bin/busybox
mount_bind() { "$BB" mount "$@"; }
umount_bind() { "$BB" umount "$@"; }

bp_mounted=""
unbind_kernel_fs() {
    for m in $bp_mounted; do umount_bind "$m" 2>/dev/null || umount_bind -l "$m" 2>/dev/null || true; done
    bp_mounted=""
}
trap unbind_kernel_fs EXIT INT TERM
# RPM packages run scriptlets; without /proc and a real /dev (the container
# rootfs ships /dev EMPTY — no /dev/null) they fail in obscure ways. Bind what we can, always undo.
if [ "${ROOT:-/}" != "/" ]; then
    for d in /proc /sys /dev /dev/pts; do
        mkdir -p "$ROOT$d" 2>/dev/null || continue
        if grep -qs " $ROOT$d " /proc/mounts; then continue; fi
        if mount_bind -o bind "$d" "$ROOT$d" 2>/dev/null; then
            bp_mounted="$ROOT$d $bp_mounted"
        else
            bp_log "warning: could not bind $d into the flavor; RPM scriptlets may warn"
        fi
    done
fi
run_in_target env PATH=/usr/sbin:/usr/bin:/sbin:/bin zypper -n install "$@" || bp_fail "Could not install selected packages. Check the network or change your selection."
bp_progress 100
