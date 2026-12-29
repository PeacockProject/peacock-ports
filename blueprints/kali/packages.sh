#!/bin/sh
# Only fixed package names can reach the package manager.
set -u
set --
if [ -n "${BP_DESKTOP_ID:-}" ] && [ "$BP_DESKTOP_ID" != none ]; then
    terminal=xfce4-terminal
    files=thunar
    browser=firefox-esr
    editor=mousepad
    case "$BP_DESKTOP_ID" in
        phosh|gnome|gnome-mobile) terminal=gnome-console; files=nautilus; browser=epiphany-browser; editor=gnome-text-editor ;;
        plasma-mobile) terminal=qmlkonsole; files=dolphin; browser=angelfish ;;
        kde-plasma) terminal=konsole; files=dolphin ;;
    esac
    [ "${ANS_pkg_terminal:-false}" = true ] && set -- "$@" "$terminal"
    [ "${ANS_pkg_files:-false}" = true ] && set -- "$@" "$files"
    [ "${ANS_pkg_browser:-false}" = true ] && set -- "$@" "$browser"
    [ "${ANS_pkg_editor:-false}" = true ] && set -- "$@" "$editor"
    [ "${ANS_pkg_wallpaper:-false}" = true ] && set -- "$@" peacock-wallpapers-kali
    case "$BP_DESKTOP_ID" in
        plasma-mobile|kde-plasma)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" plasma-dialer spacebar plasma-phonebook kamoso koko
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" kalk kclock
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" elisa haruna krecorder gstreamer1.0-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" merkuro okular ark marknote kwrite
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" kde-spectacle plasma-discover plasma-systemmonitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" kweather marble
            ;;
        *)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" gnome-calls chatty gnome-contacts gnome-snapshot loupe
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" gnome-calculator gnome-clocks
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" gnome-music totem gnome-sound-recorder gstreamer1.0-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" gnome-calendar papers file-roller bijiben gnome-text-editor
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" gnome-screenshot gnome-software gnome-system-monitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" gnome-weather gnome-maps
            ;;
    esac
fi
[ "${ANS_pkg_audit:-false}" = true ] && set -- "$@" lynis
[ "${ANS_pkg_packets:-false}" = true ] && set -- "$@" tshark tcpdump
[ "${ANS_pkg_devtools:-false}" = true ] && set -- "$@" git htop
[ "$#" -gt 0 ] || { bp_log "No extra packages selected"; exit 0; }

bp_log "Installing $*"
bp_progress 10
# Run maintainer scripts with procfs, without starting daemons in the chroot.
mounted=0
policy=0
cleanup_packages() {
    if [ "$policy" = 1 ]; then rm -f "$ROOT/usr/sbin/policy-rc.d"; fi
    if [ "$mounted" = 1 ]; then umount "$ROOT/proc" 2>/dev/null || busybox umount "$ROOT/proc"; fi
}
trap cleanup_packages EXIT
if [ ! -e "$ROOT/proc/self" ]; then
    mount -t proc proc "$ROOT/proc" 2>/dev/null || busybox mount -t proc proc "$ROOT/proc" || bp_fail "Could not mount procfs"
    mounted=1
fi
if [ ! -e "$ROOT/usr/sbin/policy-rc.d" ] && [ ! -L "$ROOT/usr/sbin/policy-rc.d" ]; then
    policy=1
    run_in_target sh -c 'printf "#!/bin/sh\nexit 101\n" > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d' || bp_fail "Could not prepare apt"
fi
# Console installs skip the desktop stage's apt update.
if [ -z "${BP_DESKTOP_ID:-}" ]; then
    run_in_target apt-get update || bp_fail "Could not update package lists"
fi
run_in_target env DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends --no-remove install "$@" || bp_fail "Could not install selected packages. Check the network or change your selection."
bp_progress 100
