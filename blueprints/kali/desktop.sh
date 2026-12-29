#!/bin/sh
# Kali desktop+DM stage. Installs the chosen desktop environment and login manager INTO the flavor
# (run_in_target = chroot $ROOT) with the flavor's own apt, then wires systemd so it actually comes
# up at boot.
#
# Provided by the blueprint runner:
#   $BP_DESKTOP_* / $BP_DM_*   resolved desktop/login catalog selection
#   run_in_target <cmd>    chroot "$ROOT" <cmd>   ($ROOT = flavor rootfs / /flavors/<active>)
#   bp_log / bp_progress / bp_fail   line-protocol helpers
set -u

[ -z "${BP_DESKTOP_ID:-}" ] && { bp_log "no desktop selected — console only"; exit 0; }

# Hardware-accelerated desktops are gated by the signed blueprint's [capabilities]
# accel probe, which the UI uses to hide them. Re-check here so a direct or stale
# answer cannot install a session that needs a GPU this kernel does not provide.
case " ${BP_DESKTOP_REQUIRES:-} " in
	*" accel "*) [ "${BP_CAP_ACCEL:-${cap_accel:-0}}" = "1" ] \
		|| bp_fail "$BP_DESKTOP_LABEL needs hardware acceleration (no DRM render node)" ;;
esac

# Package sets come from the shared catalog. Kali is Debian-derived, but the catalog uses the
# kali-desktop-* metapackages: they pull kali-desktop-core (kali-themes, kali-menu,
# kali-defaults-desktop, kali-grant-root) on top of the DE, which is the whole point of running
# Kali rather than Debian. xserver-xorg is explicit because kali-desktop-core only pulls
# xserver-xorg-legacy (the X server without the input/video driver metapackages).
# Like Debian, we install with --no-install-recommends, so the catalog names Phosh's session glue
# and its on-screen keyboard explicitly. Kali's newer phosh recommends Stevia (phosh-osk-stevia)
# rather than squeekboard — squeekboard is not in the Kali archive.
# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="network-manager wpasupplicant modemmanager pipewire-pulse libspa-0.2-bluetooth alsa-ucm-conf bluez upower pipewire wireplumber alsa-utils"
de_pkgs=${BP_DESKTOP_PACKAGES:-}
# Daisy uses the stock modem partitions through rmtfs in read-only mode.
if grep -aq 'xiaomi,daisy' /proc/device-tree/compatible 2>/dev/null; then
	de_pkgs="$de_pkgs rmtfs qrtr-tools libqmi-utils"
fi
de_native=${BP_DESKTOP_NATIVE_PACKAGES:-}

# GNOME Shell needs GDM for its lock screen. Older saved answers and
# unattended installs can bypass the wizard's GDM-only dropdown.
case "${BP_DESKTOP_ID:-}:${BP_DM_ID:-}" in
	*:gdm) ;; # Already resolved from the signed catalog.
	gnome:*|gnome-mobile:*)
		BP_DM_LABEL=GDM
		BP_DM_PACKAGES=gdm3
		BP_DM_NATIVE_PACKAGES=
		BP_DM_SERVICE=gdm3
		BP_DM_BINARY=/usr/sbin/gdm3
		;;
esac
dm_pkg=${BP_DM_PACKAGES:-}
dm_native=${BP_DM_NATIVE_PACKAGES:-}
dm_svc=${BP_DM_SERVICE:-}
# The binary path is recorded in /etc/X11/default-display-manager — the file every DM's postinst
# consults (through the shared default-x-display-manager debconf question) to decide which DM owns
# the display.
dm_bin=${BP_DM_BINARY:-}

# dpkg maintainer scripts expect /proc. peacock-init binds /dev, /run and the base-owned trees into
# the flavor before the OOBE, but on a namespace-capable kernel it leaves $ROOT/proc an empty
# directory — the guest's own /proc is only mounted later, inside its namespace. Mount one for the
# duration if we can; best effort, never fatal (dpkg copes, some postinsts just get noisier).
proc_tmp=0
if [ ! -e "$ROOT/proc/self" ]; then
	if mount -t proc proc "$ROOT/proc" 2>/dev/null || busybox mount -t proc proc "$ROOT/proc" 2>/dev/null; then
		proc_tmp=1
	else
		bp_log "note: no /proc inside the flavor — continuing without it"
	fi
fi

# In a chroot there is no init to talk to, so a service that tries to start mid-install either
# fails the package or leaves a stray daemon behind. policy-rc.d exiting 101 is the documented way
# to say "don't" — and it matters more here than on Debian, because Kali's desktop metapackages
# pull in daemons (NetworkManager, haveged) that would otherwise try to come up. It must not
# survive the stage, hence the EXIT trap.
run_in_target sh -c 'printf "#!/bin/sh\nexit 101\n" > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d' \
	|| bp_fail "could not install policy-rc.d"
cleanup() {
	run_in_target rm -f /usr/sbin/policy-rc.d 2>/dev/null || true
	if [ "$proc_tmp" = 1 ]; then
		umount "$ROOT/proc" 2>/dev/null || busybox umount "$ROOT/proc" 2>/dev/null || true
	fi
	return 0
}
trap cleanup EXIT

# Preseed the DM choice BEFORE installing. This matters much more on Kali than on Debian: every
# kali-desktop-* metapackage hard-depends on its OWN login manager (xfce->lightdm, kde->sddm,
# gnome->gdm3), so whatever the user picked, a second DM is coming in as a dependency. With this
# file already present each postinst takes it as the answer to the shared debconf question instead
# of claiming the display for whichever package happened to unpack first.
if [ -n "$dm_bin" ]; then
	run_in_target mkdir -p /etc/X11
	run_in_target sh -c "printf '%s\n' '$dm_bin' > /etc/X11/default-display-manager"
fi

bp_progress 10
bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
run_in_target env DEBIAN_FRONTEND=noninteractive apt-get update || bp_fail "apt-get update failed (no network?)"
bp_progress 25
# shellcheck disable=SC2086
run_in_target env DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical \
	apt-get -y --no-install-recommends install $hardware_pkgs $de_pkgs $dm_pkg \
	|| bp_fail "package install failed (network? disk space?)"
for svc in NetworkManager bluetooth ModemManager; do
	run_in_target systemctl enable "$svc.service" >/dev/null 2>&1 ||
		bp_log "Could not enable $svc.service"
done
# Native-repo packages (catalog `native`) come after the distro set; native.sh has already added
# the signed PeacockOS repo + key.
if [ -n "$de_native$dm_native" ]; then
	# shellcheck disable=SC2086
	run_in_target env DEBIAN_FRONTEND=noninteractive DEBIAN_PRIORITY=critical \
		apt-get -y --no-install-recommends install $de_native $dm_native \
		|| bp_fail "native package install failed (network?)"
fi
bp_progress 80

# Where a unit file lives differs between usr-merged and older layouts; resolve it rather than
# guessing, because the manual fallback below needs the real path.
unit_path() {
	for d in /usr/lib/systemd/system /lib/systemd/system; do
		if run_in_target test -e "$d/$1"; then printf '%s\n' "$d/$1"; return 0; fi
	done
	return 1
}

if [ -n "$dm_svc" ]; then
	run_in_target sh -c "printf '%s\n' '$dm_bin' > /etc/X11/default-display-manager"
	# Every Debian/Kali DM unit carries Alias=display-manager.service, so "which DM runs" is that
	# single symlink — repoint it and the DM the metapackage dragged in simply stays idle.
	run_in_target rm -f /etc/systemd/system/display-manager.service
	if ! run_in_target systemctl enable "$dm_svc.service" >/dev/null 2>&1; then
		# systemctl only does the offline (filesystem) enable once it knows it is in a chroot, and
		# it learns that from /proc — without it, it tries the bus and fails. Make the same links.
		bp_log "systemctl unavailable in the chroot — wiring $dm_svc by symlink"
		u="$(unit_path "$dm_svc.service")" || bp_fail "no systemd unit for $dm_svc"
		run_in_target ln -sf "$u" /etc/systemd/system/display-manager.service \
			|| bp_fail "could not enable $dm_svc"
	fi
	# Enabling is only half of it: the DM is wanted by graphical.target and a container image boots
	# multi-user.target, so it would never be pulled in. graphical.target still requires
	# multi-user.target, so the base's peacock-flavor-ready unit keeps firing as before.
	if ! run_in_target systemctl set-default graphical.target >/dev/null 2>&1; then
		g="$(unit_path graphical.target)" || bp_fail "no graphical.target in the flavor"
		run_in_target ln -sf "$g" /etc/systemd/system/default.target \
			|| bp_fail "could not switch to graphical.target"
	fi
	bp_log "enabled $dm_svc"
else
	# No login manager wanted — the kali-desktop-* dependency pulled one in anyway, so make sure it
	# doesn't grab the display.
	run_in_target rm -f /etc/systemd/system/display-manager.service /etc/X11/default-display-manager
	bp_log "no login manager — log in on the console and use startx"
fi
bp_progress 100
