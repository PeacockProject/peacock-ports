#!/bin/sh
# Only fixed package names can reach the package manager.
set -u
set --
if [ -n "${BP_DESKTOP_ID:-}" ] && [ "$BP_DESKTOP_ID" != none ]; then
    terminal=xfce4-terminal
    files=Thunar
    browser=firefox
    editor=mousepad
    case "$BP_DESKTOP_ID" in
        phosh|gnome|gnome-mobile) terminal=gnome-console; files=nautilus; browser=epiphany; editor=gnome-text-editor ;;
        kde-plasma|plasma-mobile) terminal=konsole; files=dolphin ;;
    esac
    [ "${ANS_pkg_terminal:-false}" = true ] && set -- "$@" "$terminal"
    [ "${ANS_pkg_files:-false}" = true ] && set -- "$@" "$files"
    [ "${ANS_pkg_browser:-false}" = true ] && set -- "$@" "$browser"
    [ "${ANS_pkg_editor:-false}" = true ] && set -- "$@" "$editor"
    [ "${ANS_pkg_wallpaper:-false}" = true ] && set -- "$@" peacock-wallpapers-void
    case "$BP_DESKTOP_ID" in
        plasma-mobile|kde-plasma)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" chatty gnome-contacts kamoso loupe
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" gnome-calculator kclock
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" elisa haruna krecorder gst-libav
            [ "${ANS_pkg_office:-false}" = true ] && set -- "$@" merkuro okular ark marknote kwrite
            [ "${ANS_pkg_tools:-false}" = true ] && set -- "$@" spectacle discover plasma-systemmonitor
            [ "${ANS_pkg_maps:-false}" = true ] && set -- "$@" kweather marble
            ;;
        *)
            [ "${ANS_pkg_mobile:-false}" = true ] && set -- "$@" chatty gnome-contacts snapshot loupe
            [ "${ANS_pkg_utilities:-false}" = true ] && set -- "$@" gnome-calculator gnome-clocks
            [ "${ANS_pkg_media:-false}" = true ] && set -- "$@" gnome-music totem gnome-sound-recorder gst-libav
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
run_in_target xbps-install -Sy "$@" || bp_fail "Could not install selected packages. Check the network or change your selection."
bp_progress 100
