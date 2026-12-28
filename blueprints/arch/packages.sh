#!/bin/sh
# Only fixed package names can reach the package manager.
set -u
set --
if [ -n "${BP_DESKTOP_ID:-}" ]; then
    terminal=xfce4-terminal
    files=thunar
    browser=firefox
    case "$BP_DESKTOP_ID" in
        kde-plasma|plasma-mobile) terminal=konsole; files=dolphin ;;
    esac
    [ "${ANS_pkg_terminal:-false}" = true ] && set -- "$@" "$terminal"
    [ "${ANS_pkg_files:-false}" = true ] && set -- "$@" "$files"
    [ "${ANS_pkg_browser:-false}" = true ] && set -- "$@" "$browser"
    [ "${ANS_pkg_editor:-false}" = true ] && set -- "$@" mousepad
fi
[ "${ANS_pkg_devtools:-false}" = true ] && set -- "$@" git htop
[ "$#" -gt 0 ] || { bp_log "No extra packages selected"; exit 0; }

bp_log "Installing $*"
bp_progress 10
mode=-S
# Console installs have no previous sync. Keep Arch upgrades atomic.
[ -n "${BP_DESKTOP_ID:-}" ] || mode=-Syu
run_in_target pacman "$mode" --needed --noconfirm "$@" || bp_fail "Could not install selected packages. Check the network or change your selection."
bp_progress 100
