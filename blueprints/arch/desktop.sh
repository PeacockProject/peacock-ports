#!/bin/sh
# Arch desktop+DM stage (referenced by configure.toml `action_script`). Installs the chosen desktop
# environment and login manager INTO the flavor (run_in_target = chroot $ROOT) using the flavor's
# own pacman, then enables the DM so it starts after the OOBE completes.
#
# Provided by the blueprint runner:
#   $ANS_desktop $ANS_dm   captured answers
#   run_in_target <cmd>    chroot "$ROOT" <cmd>   ($ROOT = flavor rootfs / /flavors/<active>)
#   bp_log / bp_progress / bp_fail   line-protocol helpers
set -u

[ "$ANS_desktop" = "none" ] && { bp_log "no desktop selected — console only"; exit 0; }

# Hardware-accelerated desktops are gated by the signed blueprint's [capabilities]
# accel probe, which the UI uses to hide them. Re-check here so a direct or stale
# answer cannot install a session that needs a GPU this kernel does not provide.
accel=${BP_CAP_ACCEL:-${cap_accel:-0}}
case "$ANS_desktop" in
	"KDE Plasma"|GNOME|Phosh|"Plasma Mobile"|"GNOME Mobile")
		[ "$accel" = "1" ] || bp_fail "$ANS_desktop needs hardware acceleration (no DRM render node)"
		;;
esac

# Arch ARM's `gnome`/`gnome-extra` groups still pull long-removed libsoup 2.x
# packages (gnome-books/boxes/documents), so install the current core set
# explicitly. gnome-shell/session pull gsd, mutter, pipewire and xwayland.
gnome_pkgs="gnome-shell gnome-session gnome-control-center gnome-terminal nautilus gnome-keyring gnome-backgrounds xdg-desktop-portal-gnome"

# Desktop environment -> package set. The mobile sessions are native Arch
# packages (extra); Sway also gets its idle/lock helpers because the Peacock
# lockscreen port hooks into swayidle/swaylock.
case "$ANS_desktop" in
	XFCE)         de_pkgs="xfce4 xfce4-goodies xorg-server" ;;
	"KDE Plasma") de_pkgs="plasma-meta kde-applications-meta" ;;
	GNOME|"GNOME Mobile") de_pkgs="$gnome_pkgs" ;;
	# phosh depends on the phosh-osk-provider virtual (squeekboard provides it);
	# install the keyboard and settings app explicitly so the session is complete.
	Phosh)        de_pkgs="phosh squeekboard phosh-mobile-settings" ;;
	# plasma-settings is only an optdepend of plasma-mobile, not a hard dependency.
	"Plasma Mobile") de_pkgs="plasma-mobile plasma-settings" ;;
	Sway)         de_pkgs="sway swayidle swaylock swaybg foot" ;;
	*)            bp_fail "unknown desktop: $ANS_desktop" ;;
esac

# Login manager -> package + service name (openrc service id; systemd unit is <name>.service).
case "${ANS_dm:-none}" in
	SDDM)    dm_pkg="sddm";    dm_svc="sddm" ;;
	LightDM) dm_pkg="lightdm lightdm-gtk-greeter"; dm_svc="lightdm" ;;
	GDM)     dm_pkg="gdm";     dm_svc="gdm" ;;
	none)    dm_pkg="";        dm_svc="" ;;
	*)       bp_fail "unknown login manager: $ANS_dm" ;;
esac

# ---- shell helpers (the base is busybox; a full flavor has util-linux) ----
have() { command -v "$1" >/dev/null 2>&1; }
mnt()  { if have mount;   then mount "$@";   else busybox mount "$@";   fi; }
umnt() { if have umount;  then umount "$@";  else busybox umount "$@";  fi; }
is_mnt() { if have mountpoint; then mountpoint -q "$1"; else busybox mountpoint -q "$1"; fi; }
run_timeout() {
	if have timeout; then timeout 20 "$@"
	elif have busybox && busybox --list 2>/dev/null | grep -qx timeout; then busybox timeout 20 "$@"
	else "$@"; fi
}

# pacman's CheckSpace refuses a chroot whose / is not a mount point, and its
# signature/sandbox checks need /proc + /dev visible in the target. Bind the
# target on itself first, then (re)mount the pseudo-filesystems under it.
cleanup_mounts() {
	R="$ROOT"
	[ "$R" = "/" ] && return 0
	for d in dev/pts dev/shm dev sys proc; do
		is_mnt "$R/$d" && umnt "$R/$d" 2>/dev/null || true
	done
	is_mnt "$R" && umnt "$R" 2>/dev/null || true
}
trap cleanup_mounts EXIT

mount_target() {
	R="$ROOT"
	[ "$R" = "/" ] && return 0
	mkdir -p "$R/proc" "$R/sys" "$R/dev"
	if ! is_mnt "$R"; then
		mnt --bind "$R" "$R" || bp_fail "could not bind-mount $R onto itself"
	fi
	is_mnt "$R/proc" || mnt -t proc proc "$R/proc" || bp_fail "could not mount /proc in $R"
	is_mnt "$R/sys"  || mnt --bind /sys "$R/sys"        || bp_fail "could not mount /sys in $R"
	is_mnt "$R/dev"  || mnt --bind /dev "$R/dev"        || bp_fail "could not mount /dev in $R"
	mkdir -p "$R/dev/pts" "$R/dev/shm" 2>/dev/null || true
	is_mnt "$R/dev/pts" || mnt --bind /dev/pts "$R/dev/pts" 2>/dev/null || true
	is_mnt "$R/dev/shm" || mnt --bind /dev/shm "$R/dev/shm" 2>/dev/null || true
	[ -e "$R/etc/mtab" ] || ln -sf ../proc/self/mounts "$R/etc/mtab" 2>/dev/null || true
	if [ ! -s "$R/etc/resolv.conf" ] && [ -s /etc/resolv.conf ]; then
		cp /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null || true
	fi
}

# The daisy RTC does not survive reboot, so the clock starts at 1970. Package
# signatures/GPG key validity need a sane time before pacman touches the DB.
sync_clock() {
	year=$(date -u +%Y 2>/dev/null || echo 1970)
	if [ "$year" -ge 2024 ] 2>/dev/null; then return 0; fi
	bp_log "clock is wrong ($(date -u 2>/dev/null)) — syncing over NTP"
	if have ntpd; then
		run_timeout ntpd -q -n -p pool.ntp.org >/dev/null 2>&1 || true
	elif have busybox && busybox --list 2>/dev/null | grep -qx ntpd; then
		run_timeout busybox ntpd -q -n -p pool.ntp.org >/dev/null 2>&1 || true
	fi
	year=$(date -u +%Y 2>/dev/null || echo 1970)
	if [ "$year" -lt 2024 ] 2>/dev/null; then
		bp_log "warning: clock still looks wrong; package signature checks may fail"
	else
		bp_log "clock set to $(date -u '+%Y-%m-%d %H:%M UTC')"
	fi
}

# Landlock gates pacman 7's sandbox. New daisy kernels enable it; older ones do
# not. Normalize pacman.conf for the kernel actually running so the install
# uses the sandbox when possible and still works on an un-updated kernel.
landlock_enabled() {
	if [ ! -r /sys/kernel/security/lsm ] && [ -d /sys/kernel/security ]; then
		is_mnt /sys/kernel/security || mnt -t securityfs securityfs /sys/kernel/security 2>/dev/null || true
	fi
	if [ -r /sys/kernel/security/lsm ]; then
		grep -qw landlock /sys/kernel/security/lsm && return 0
		return 1
	fi
	cfg=""
	for c in /boot/config "$ROOT/boot/config"; do [ -r "$c" ] && { cfg="$c"; break; }; done
	[ -n "$cfg" ] || return 1
	grep -q '^CONFIG_SECURITY_LANDLOCK=y' "$cfg" || return 1
	case " $(cat /proc/cmdline 2>/dev/null) " in
		*" lsm="*)
			grep -q 'lsm=[^ ]*landlock' /proc/cmdline 2>/dev/null && return 0
			return 1
			;;
		*) return 0 ;;
	esac
}

mount_target
sync_clock

# pacman-key --init/populate is part of a normal Arch install but the mirrored
# base tarball ships only /usr/share/pacman/keyrings. Without this every package
# fails signature verification.
if [ ! -d "$ROOT/etc/pacman.d/gnupg" ]; then
	bp_log "initializing the pacman keyring"
	run_in_target pacman-key --init >/dev/null 2>&1 || bp_fail "pacman-key --init failed"
	run_in_target pacman-key --populate archlinuxarm >/dev/null 2>&1 || bp_fail "pacman-key --populate failed"
fi

if [ -f "$ROOT/etc/pacman.conf" ]; then
	if landlock_enabled; then
		sed -i 's/^[[:space:]]*DisableSandbox/#DisableSandbox/' "$ROOT/etc/pacman.conf"
		bp_log "Landlock available — pacman sandbox enabled"
	else
		sed -i 's/^#*[[:space:]]*DisableSandbox/DisableSandbox/' "$ROOT/etc/pacman.conf"
		bp_log "Landlock unavailable — pacman sandbox disabled for this install"
	fi
fi

# -Syu (not -Sy + -S): Arch only honors package `replaces` during a sysupgrade.
# Without it the openssl 3 -> openssl-3/openssl 4 transition collides with the
# installed libcrypto and the whole desktop transaction aborts.
bp_progress 15
bp_log "upgrading the Arch base (required before a desktop install)"
run_in_target pacman -Syu --noconfirm || bp_fail "system upgrade failed (network?)"

bp_progress 55
bp_log "installing $ANS_desktop${ANS_dm:+ ($ANS_dm)} — this downloads packages"
# shellcheck disable=SC2086
run_in_target pacman -S --noconfirm --needed $de_pkgs $dm_pkg || bp_fail "package install failed (network?)"
bp_progress 90

# Enable the DM so it starts on the next boot (after OOBE finishes). Detect the flavor's init.
if [ -n "$dm_svc" ]; then
	if run_in_target test -x /usr/lib/systemd/systemd; then
		run_in_target systemctl enable "${dm_svc}.service" || bp_fail "could not enable $dm_svc (systemd)"
		run_in_target systemctl set-default graphical.target >/dev/null 2>&1 || true
	else
		run_in_target rc-update add "$dm_svc" default || bp_fail "could not enable $dm_svc (openrc)"
	fi
	bp_log "enabled $dm_svc"
fi
bp_progress 100
