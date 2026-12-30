#!/bin/sh
# Arch desktop+DM stage (referenced by configure.toml `action_script`). Installs the chosen desktop
# environment and login manager INTO the flavor (run_in_target = chroot $ROOT) using the flavor's
# own pacman, then enables the DM so it starts after the OOBE completes.
#
# Provided by the blueprint runner:
#   $BP_DESKTOP_* / $BP_DM_*   resolved desktop/login catalog selection
#   run_in_target <cmd>    chroot "$ROOT" <cmd>   ($ROOT = flavor rootfs / /flavors/<active>)
#   bp_log / bp_progress / bp_fail   line-protocol helpers
set -u

# Hardware-accelerated desktops are gated by the signed blueprint's [capabilities]
# accel probe, which the UI uses to hide them. Re-check here so a direct or stale
# answer cannot install a session that needs a GPU this kernel does not provide.
case " ${BP_DESKTOP_REQUIRES:-} " in
	*" accel "*) [ "${BP_CAP_ACCEL:-${cap_accel:-0}}" = "1" ] \
		|| bp_fail "$BP_DESKTOP_LABEL needs hardware acceleration (no DRM render node)" ;;
esac

# Package sets come from the shared catalog. Arch ARM's `gnome`/`gnome-extra`
# groups still pull long-removed libsoup 2.x packages (gnome-books/boxes/
# documents), so the catalog lists the current core set explicitly; it also
# names Phosh's keyboard/settings app and Plasma Mobile's settings app, which
# are only optdepends upstream. Sway gets its idle/lock helpers because the
# Peacock lockscreen port hooks into swayidle/swaylock.
# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="networkmanager wpa_supplicant modemmanager bluez-utils pipewire-audio pipewire-pulse alsa-ucm-conf bluez upower pipewire wireplumber alsa-utils"
de_pkgs=${BP_DESKTOP_PACKAGES:-}
de_native=${BP_DESKTOP_NATIVE_PACKAGES:-}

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

run_timeout() {
	if have timeout; then timeout 20 "$@"
	elif have busybox && busybox --list 2>/dev/null | grep -qx timeout; then busybox timeout 20 "$@"
	else "$@"; fi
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
bp_log "upgrading the Arch base and installing sudo"
run_in_target pacman -Syu --noconfirm --needed sudo || bp_fail "Arch upgrade or sudo install failed"

# Validate before activating the drop-in. A dot keeps the temporary file
# out of sudoers.d processing, including during a setup retry.
run_in_target /bin/sh -ec '
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    test -x /usr/bin/sudo
    test -u /usr/bin/sudo
    mkdir -p /etc/sudoers.d
    policy=/etc/sudoers.d/10-peacock-wheel
    tmp=$(mktemp "$policy.XXXXXX")
    trap "rm -f $tmp" EXIT
    printf "%s\n" "%wheel ALL=(ALL:ALL) PASSWD: ALL" > "$tmp"
    chmod 0440 "$tmp"
    visudo -cf "$tmp"
    mv -f "$tmp" "$policy"
    visudo -c
' || bp_fail "Could not configure password-required sudo for wheel"

case "${BP_DESKTOP_ID:-}" in
    ""|none) bp_log "console only — sudo configured"; bp_progress 100; exit 0 ;;
esac

bp_progress 55
bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
# shellcheck disable=SC2086
run_in_target pacman -S --noconfirm --needed $hardware_pkgs $de_pkgs $dm_pkg || bp_fail "package install failed (network?)"
if run_in_target test -x /usr/lib/systemd/systemd; then
	for svc in NetworkManager bluetooth ModemManager; do
		run_in_target systemctl enable "$svc.service" ||
			bp_fail "Could not enable $svc.service"
	done
else
	for svc in networkmanager bluetooth modemmanager; do
		run_in_target rc-update add "$svc" default || bp_fail "Could not enable $svc"
	done
fi
# Native-repo packages (catalog `native`) come after the distro set; native.sh
# has already added the signed PeacockOS repo + key.
if [ -n "$de_native$dm_native" ]; then
	# shellcheck disable=SC2086
	run_in_target pacman -S --noconfirm --needed $de_native $dm_native \
		|| bp_fail "native package install failed (network?)"
fi
bp_progress 90

# Enable the DM so it starts on the next boot (after OOBE finishes). Detect the flavor's init.
if [ -n "$dm_svc" ]; then
	if run_in_target test -x /usr/lib/systemd/systemd; then
		run_in_target systemctl enable "${dm_svc}.service" || bp_fail "could not enable $dm_svc (systemd)"
		run_in_target systemctl set-default graphical.target >/dev/null 2>&1 || true
	else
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
	fi
	bp_log "enabled $dm_svc"
fi
bp_progress 100
