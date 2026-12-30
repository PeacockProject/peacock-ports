#!/bin/sh
# Alpine desktop+DM stage. Installs the chosen desktop and login manager INTO the flavor
# (run_in_target = chroot $ROOT) with the flavor's own apk, then enables the services with OpenRC
# so they come up on the boot after the OOBE finishes.
#
# Package names come from the shared desktop/login catalog (catalog = "desktop"/"login" in
# configure.toml); this script only carries the Alpine-specific glue:
#   * Alpine splits every OpenRC init script into a separate `<pkg>-openrc` subpackage. The catalog
#     names those subpackages for the login managers; installing `sddm` alone gives you the binary
#     and NO /etc/init.d/sddm.
#   * The minirootfs has no X stack at all, not even fonts or DRI — the DE metapackages don't pull
#     an X server, so it's listed explicitly.
#
# Provided by the runner: $BP_DESKTOP_* / $BP_DM_* (resolved catalog selection),
# run_in_target, bp_log/bp_progress/bp_fail.
set -u

[ -z "${BP_DESKTOP_ID:-}" ] && { bp_log "no desktop selected — console only"; exit 0; }

# A catalog entry may require a capability (e.g. accel). The UI hides it when the probe fails;
# re-check here so a direct or stale answer cannot install a session this kernel cannot run.
case " ${BP_DESKTOP_REQUIRES:-} " in
	*" accel "*) [ "${BP_CAP_ACCEL:-${cap_accel:-0}}" = "1" ] \
		|| bp_fail "$BP_DESKTOP_LABEL needs hardware acceleration (no DRM render node)" ;;
esac

# Everything a graphical session needs regardless of which DE was picked. elogind is Alpine's
# logind (seat/session management); without it neither SDDM nor a Plasma/GNOME session can claim
# the seat.
common_pkgs="xorg-server xf86-input-libinput xf86-video-fbdev mesa-dri-gallium font-dejavu \
setxkbmap dbus dbus-openrc elogind elogind-openrc polkit-elogind"

# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="networkmanager networkmanager-openrc networkmanager-wifi networkmanager-wwan wpa_supplicant modemmanager modemmanager-openrc bluez-openrc bluez-btmgmt pipewire-pulse pipewire-spa-bluez alsa-ucm-conf bluez upower pipewire wireplumber alsa-utils"
de_pkgs=${BP_DESKTOP_PACKAGES:-}
de_native=${BP_DESKTOP_NATIVE_PACKAGES:-}

# GNOME Shell needs GDM for its lock screen. Older saved answers and
# unattended installs can bypass the wizard's GDM-only dropdown.
case "${BP_DESKTOP_ID:-}:${BP_DM_ID:-}" in
	*:gdm) ;; # Already resolved from the signed catalog.
	gnome:*|gnome-mobile:*)
		BP_DM_LABEL=GDM
		BP_DM_PACKAGES="gdm gdm-openrc"
		BP_DM_NATIVE_PACKAGES=
		BP_DM_SERVICE=gdm
		;;
esac
dm_pkg=${BP_DM_PACKAGES:-}
dm_native=${BP_DM_NATIVE_PACKAGES:-}
dm_svc=${BP_DM_SERVICE:-}

bp_progress 10
bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
# shellcheck disable=SC2086
run_in_target apk add --no-cache $common_pkgs $hardware_pkgs $de_pkgs $dm_pkg \
	|| bp_fail "package install failed (network?)"
# Native-repo packages (catalog `native`) come after the distro set; native.sh has already added
# the signed PeacockOS repo + key.
if [ -n "$de_native$dm_native" ]; then
	# shellcheck disable=SC2086
	run_in_target apk add --no-cache $de_native $dm_native \
		|| bp_fail "native package install failed (network?)"
fi
bp_progress 75

# Device nodes for input/DRM come from eudev, which must run in the sysinit runlevel before
# anything graphical. Best-effort per service: the exact script names vary across Alpine releases
# and a missing optional one must not fail the whole install.
for svc in udev udev-trigger udev-settle; do
	run_in_target rc-update add "$svc" sysinit >/dev/null 2>&1 \
		|| bp_log "note: no '$svc' service to enable"
done
for svc in dbus elogind networkmanager bluetooth modemmanager; do
	run_in_target rc-update add "$svc" default >/dev/null 2>&1 \
		|| bp_log "note: no '$svc' service to enable"
done
bp_progress 90

# The DM is the one service whose absence would leave a graphical install with no way in, so this
# one IS fatal.
if [ -n "$dm_svc" ]; then
	cat > "$ROOT/etc/init.d/peacock-splash" <<'EOF'
#!/sbin/openrc-run
depend() { before sddm lightdm gdm gdm3; }
start() {
    if [ -r /run/peacock/release-display ]; then
        /bin/sh /run/peacock/release-display || :
    fi
    return 0
}
EOF
	chmod 755 "$ROOT/etc/init.d/peacock-splash"
	run_in_target rc-update add peacock-splash default || bp_log "splash hook unavailable"
	run_in_target rc-update add "$dm_svc" default || bp_fail "could not enable $dm_svc (openrc)"
	bp_log "enabled $dm_svc"
fi
bp_progress 100
