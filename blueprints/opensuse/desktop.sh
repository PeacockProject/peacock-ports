#!/bin/sh
# openSUSE desktop+DM stage (referenced by configure.toml `script`). Installs the chosen desktop
# environment and login manager INTO the flavor (run_in_target = chroot $ROOT) using the flavor's
# own zypper, then enables the DM so it starts after the OOBE completes.
#
# Provided by the blueprint runner:
#   $ANS_desktop $ANS_dm   captured answers
#   run_in_target <cmd>    chroot "$ROOT" <cmd>   ($ROOT = flavor rootfs / /flavors/<active>)
#   bp_log / bp_progress / bp_fail   line-protocol helpers
set -u

[ "$ANS_desktop" = "none" ] && { bp_log "no desktop selected — console only"; exit 0; }

# The base's util-linux mount/umount are dynamic binaries but the base ships no working glibc
# loader, so executing them returns ENOENT and the bind mounts below silently fail (zypper then
# warns "/proc is not mounted" and RPM scriptlets misbehave). busybox is static and a base dependency.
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

# openSUSE ships desktops as *patterns*. These package names were checked against the live
# ports/aarch64 Tumbleweed OSS repo: patterns-xfce-xfce and patterns-gnome-gnome are built per-arch
# (aarch64), patterns-kde-kde_plasma is noarch. XFCE additionally gets an X server pulled in
# explicitly because it has no Wayland session to fall back on.
case "$ANS_desktop" in
	XFCE)         de_pkgs="patterns-xfce-xfce xorg-x11-server" ;;
	"KDE Plasma") de_pkgs="patterns-kde-kde_plasma" ;;
	GNOME|"GNOME Mobile") de_pkgs="patterns-gnome-gnome" ;;
	# No phosh/plasma-mobile in the openSUSE OSS repos; Sway is the mobile
	# option there (with its idle/lock helpers for the Peacock lockscreen).
	Sway)         de_pkgs="sway swayidle swaylock swaybg foot" ;;
	*)            bp_fail "unknown desktop: $ANS_desktop" ;;
esac

# Login manager -> package(s) + systemd unit.
case "${ANS_dm:-none}" in
	SDDM)    dm_pkg="sddm";                        dm_svc="sddm" ;;
	LightDM) dm_pkg="lightdm lightdm-gtk-greeter"; dm_svc="lightdm" ;;
	none)    dm_pkg="";                            dm_svc="" ;;
	*)       bp_fail "unknown login manager: $ANS_dm" ;;
esac

bp_progress 10
# First contact with the repos in a fresh rootfs: refresh metadata and take the repo signing keys
# non-interactively, otherwise every install stops on a key-trust prompt.
in_flavor zypper -n --gpg-auto-import-keys refresh || bp_fail "zypper refresh failed (network?)"
bp_progress 25

# The minimal flavor rootfs was assembled without Recommends, so systemd's `udev`
# recommendation was never pulled in. Without the udev daemon, logind never tags the DRM card
# master-of-seat (seat0 CanGraphical=no) and LightDM/SDDM waits forever with no greeter.
in_flavor zypper -n install udev || bp_fail "udev install failed (network?)"

bp_log "installing $ANS_desktop ${ANS_dm:+($ANS_dm)} — this downloads packages"
# NOTE: no --no-recommends. openSUSE patterns pull most of their content through Recommends, so
# suppressing them would "install" a desktop that is an empty metapackage.
# shellcheck disable=SC2086
in_flavor zypper -n install $de_pkgs || bp_fail "desktop install failed (network?)"
bp_progress 70

if [ -n "$dm_svc" ]; then
	# openSUSE ships /etc/systemd/system/display-manager.service as a symlink to
	# display-manager-legacy.service. `systemctl enable` refuses to replace an existing alias
	# ("File ... already exists and is a symlink to ..."), and the DM package's scriptlets trip
	# over it too. The alias is not a real unit (units live in /usr/lib/systemd/system), so drop
	# it and disable any other manager before installing/enabling the chosen one.
	rm -f "$ROOT/etc/systemd/system/display-manager.service"
	for other in gdm lightdm sddm xdm; do
		[ "$other" = "$dm_svc" ] && continue
		in_flavor systemctl disable "$other.service" >/dev/null 2>&1 || true
	done
fi

if [ -n "$dm_pkg" ]; then
	# shellcheck disable=SC2086
	in_flavor zypper -n install $dm_pkg || bp_fail "login manager install failed (network?)"
fi
bp_progress 85

if [ -n "$dm_svc" ]; then
	# The DM's scriptlet may have recreated the alias; remove it again so enable owns it.
	rm -f "$ROOT/etc/systemd/system/display-manager.service"
	# `systemctl enable` / `set-default` are pure filesystem operations, so they work fine in a
	# chroot with no systemd running. Both are needed: enable wires up display-manager.service,
	# set-default stops the guest booting straight into multi-user.target with no DM.
	in_flavor systemctl enable "${dm_svc}.service" || bp_fail "could not enable $dm_svc"
	in_flavor systemctl set-default graphical.target \
		|| bp_log "warning: could not set graphical.target as the default — the DM may not start"
	# openSUSE's legacy sysconfig switch, honoured by display-manager.service when that file exists.
	if [ -f "$ROOT/etc/sysconfig/displaymanager" ]; then
		sed -i "s/^DISPLAYMANAGER=.*/DISPLAYMANAGER=\"$dm_svc\"/" "$ROOT/etc/sysconfig/displaymanager" || true
	fi
	bp_log "enabled $dm_svc"
fi
bp_progress 100
