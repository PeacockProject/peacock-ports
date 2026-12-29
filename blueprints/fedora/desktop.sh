#!/bin/sh
# Fedora desktop+DM stage (referenced by configure.toml `script`). Installs the chosen desktop
# environment and login manager INTO the flavor (run_in_target = chroot $ROOT) using the flavor's
# own dnf, then enables the DM so it starts after the OOBE completes.
#
# Provided by the blueprint runner:
#   $BP_DESKTOP_* / $BP_DM_*   resolved desktop/login catalog selection
#   run_in_target <cmd>    chroot "$ROOT" <cmd>   ($ROOT = flavor rootfs / /flavors/<active>)
#   bp_log / bp_progress / bp_fail   line-protocol helpers
set -u

# PRP's install glue creates peacock-flavor-ready.service and its multi-user.target.wants symlink.
# A desktop dnf transaction can run `systemctl preset-all`; Fedora's 99-default-disable.preset then
# removes that symlink. Without it the flavor never writes /run/peacock/flavor-ready, and
# peacock-init kills a perfectly healthy boot at the 90 s watchdog. Re-assert it after every
# package install and leave a preset behind so later transactions keep it enabled. Preset files are
# first-match-wins, so this MUST sort before Fedora's 99-default-disable.preset (which is `disable *`).
ensure_flavor_ready() {
	unit="$ROOT/etc/systemd/system/peacock-flavor-ready.service"
	[ -f "$unit" ] || return 0
	mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants" \
		"$ROOT/etc/systemd/system-preset"
	ln -sf ../peacock-flavor-ready.service \
		"$ROOT/etc/systemd/system/multi-user.target.wants/peacock-flavor-ready.service"
	rm -f "$ROOT/etc/systemd/system-preset/99-peacock.preset"
	printf 'enable peacock-flavor-ready.service\n' > \
		"$ROOT/etc/systemd/system-preset/50-peacock.preset"
}

[ -z "${BP_DESKTOP_ID:-}" ] && { ensure_flavor_ready; bp_log "no desktop selected — console only"; exit 0; }

# Hardware-accelerated desktops are gated by the signed blueprint's [capabilities]
# accel probe, which the UI uses to hide them. Re-check here so a direct or stale
# answer cannot install a session that needs a GPU this kernel does not provide.
case " ${BP_DESKTOP_REQUIRES:-} " in
	*" accel "*) [ "${BP_CAP_ACCEL:-${cap_accel:-0}}" = "1" ] \
		|| bp_fail "$BP_DESKTOP_LABEL needs hardware acceleration (no DRM render node)" ;;
esac

# The base's util-linux mount/umount are dynamic binaries but the base ships no working glibc
# loader, so executing them returns ENOENT and the bind mounts below silently fail (dnf then warns
# "/proc is not mounted" and RPM scriptlets misbehave). busybox is static and a base dependency.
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
# A desktop install runs thousands of RPM scriptlets; without /proc and a real /dev (the container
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
in_flavor() { run_in_target /bin/sh -c 'PATH=/usr/sbin:/usr/bin:/sbin:/bin; exec "$@"' sh "$@"; }

# Re-point DNS at whatever the RUNNING base is using: prep-base.sh copied the installer's
# resolv.conf, which predates the network the user just joined in the OOBE, and this is the stage
# that actually needs name resolution. (Plain file, never a symlink — see prep-base.sh.)
if [ -s /etc/resolv.conf ]; then
	rm -f "$ROOT/etc/resolv.conf"
	cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || true
fi

# Package sets come from the shared catalog. Fedora-specific notes:
#   * XFCE/KDE/GNOME use comps environment specs (`@xfce-desktop-environment`, …) verified against
#     Fedora 43's comps-Everything.aarch64.xml; GNOME has no environment id, so its spec is the
#     plain `@gnome-desktop` group.
#   * the catalog's `fallback` is the leaner same-DE <group> for `group install`, in case this
#     image's dnf5 declines an environment spec.
# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="NetworkManager NetworkManager-wifi NetworkManager-wwan wpa_supplicant ModemManager pipewire-pulseaudio alsa-ucm bluez upower pipewire wireplumber alsa-utils"
de_spec=${BP_DESKTOP_PACKAGES:-}
de_alt=${BP_DESKTOP_FALLBACK:-}
de_native=${BP_DESKTOP_NATIVE_PACKAGES:-}
# Fedora's GTK greeter package is `lightdm-gtk`; there is no `lightdm-gtk-greeter` (that name only
# exists as lightdm-gtk-greeter-settings).

# GNOME Shell needs GDM for its lock screen. Older saved answers and
# unattended installs can bypass the wizard's GDM-only dropdown.
case "${BP_DESKTOP_ID:-}:${BP_DM_ID:-}" in
	*:gdm) ;; # Already resolved from the signed catalog.
	gnome:*|gnome-mobile:*)
		BP_DM_LABEL=GDM
		BP_DM_PACKAGES=gdm
		BP_DM_NATIVE_PACKAGES=
		BP_DM_SERVICE=gdm
		;;
esac
dm_pkg=${BP_DM_PACKAGES:-}
dm_native=${BP_DM_NATIVE_PACKAGES:-}
dm_svc=${BP_DM_SERVICE:-}

bp_progress 10
bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
# Weak deps deliberately stay ON here: a Fedora desktop group leans on Recommends for its session
# plumbing (portals, audio, themes, input) and comes out unusable without them. Phosh/Plasma
# Mobile/Sway are plain package lists (de_alt empty), so only fall back to a group when there is one.
# shellcheck disable=SC2086
in_flavor dnf -y install $hardware_pkgs $de_spec \
	|| { [ -n "$de_alt" ] && in_flavor dnf -y group install "$de_alt" && in_flavor dnf -y install $hardware_pkgs; } \
	|| bp_fail "desktop install failed (network?)"
for svc in NetworkManager bluetooth ModemManager; do
	in_flavor systemctl enable "$svc.service" >/dev/null 2>&1 ||
		bp_log "Could not enable $svc.service"
done
# Native-repo packages (catalog `native`) come after the distro set; native.sh has already added
# the signed PeacockOS repo + key.
if [ -n "$de_native" ]; then
	# shellcheck disable=SC2086
	in_flavor dnf -y install $de_native || bp_fail "native package install failed (network?)"
fi
ensure_flavor_ready
bp_progress 70

if [ -n "$dm_svc" ]; then
	# A desktop group may have pulled and preset-enabled its own DM (gdm.service in the GNOME
	# group), leaving /etc/systemd/system/display-manager.service as a symlink to the wrong unit.
	# `systemctl enable` refuses to replace an existing alias ("File ... already exists and is a
	# symlink to ..."), and the new DM's RPM preset scriptlet trips over it too. The alias is not a
	# real unit (units live in /usr/lib/systemd/system), so drop it and disable any other manager
	# before installing/enabling the chosen one.
	rm -f "$ROOT/etc/systemd/system/display-manager.service"
	for other in gdm lightdm sddm; do
		[ "$other" = "$dm_svc" ] && continue
		in_flavor systemctl disable "$other.service" >/dev/null 2>&1 || true
	done
fi

if [ -n "$dm_pkg$dm_native" ]; then
	# shellcheck disable=SC2086
	in_flavor dnf -y install $dm_pkg $dm_native \
		|| bp_fail "login manager install failed (network?)"
	ensure_flavor_ready
fi
bp_progress 85

if [ -n "$dm_svc" ]; then
	# The flavor runs with container=peacock, so systemd's getty generator starts
	# console-getty.service on /dev/console (tty1). SDDM's unit only conflicts with
	# getty@tty1.service, so agetty keeps the VT and sddm-helper's TIOCSCTTY fails with
	# EPERM ("Failed to take control of /dev/tty1"). Mask the container console getty so
	# the DM can claim tty1; getty@tty1 is stopped by the DM's own Conflicts=.
	ln -sf /dev/null "$ROOT/etc/systemd/system/console-getty.service"
	# The DM's preset scriptlet may have recreated the alias; remove it again so enable owns it.
	rm -f "$ROOT/etc/systemd/system/display-manager.service"
	# `systemctl enable` / `set-default` are pure filesystem operations, so they work fine in a
	# chroot with no systemd running. Both are needed: enable wires up display-manager.service,
	# set-default stops the guest booting straight into multi-user.target with no DM.
	in_flavor systemctl enable "${dm_svc}.service" || bp_fail "could not enable $dm_svc"
	in_flavor systemctl set-default graphical.target \
		|| bp_log "warning: could not set graphical.target as the default — the DM may not start"
	bp_log "enabled $dm_svc"
fi
bp_progress 100
