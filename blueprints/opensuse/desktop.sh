#!/bin/sh
# openSUSE desktop+DM stage (referenced by configure.toml `script`). Installs the chosen desktop
# environment and login manager INTO the flavor (run_in_target = chroot $ROOT) using the flavor's
# own zypper, then enables the DM so it starts after the OOBE completes.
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

# Package sets come from the shared catalog. openSUSE ships desktops as *patterns*; the catalog
# uses the ports/aarch64 Tumbleweed OSS names (patterns-xfce-xfce and patterns-gnome-gnome are
# per-arch, patterns-kde-kde_plasma is noarch). XFCE additionally gets an X server because it has
# no Wayland session to fall back on. Phosh comes from the PinePhone OBS repo added below (the OSS
# repo has no phosh/phoc); Plasma Mobile is the OSS plasma6-mobile package.
# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="NetworkManager NetworkManager-wwan wpa_supplicant ModemManager pipewire-pulseaudio pipewire-spa-plugins-0_2 alsa-ucm-conf bluez upower pipewire wireplumber alsa-utils"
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

bp_progress 10

# Phosh is not in the openSUSE OSS repos. Add the PinePhone OBS repository
# with its pinned signing key only when Phosh was chosen. Priority 120 keeps it
# below OSS (99), so it can supply phosh/phoc without replacing core libraries.
pinephone_repo=https://download.opensuse.org/repositories/devel:/ARM:/Factory:/Contrib:/PinePhone/standard
pinephone_key_sha256=fecc698857402d39466ee716acaf293f272470640458c32ce4aea6d080bd3d3b
fetch_url() {
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL "$1" -o "$2"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O "$2" "$1"
	elif command -v busybox >/dev/null 2>&1; then
		busybox wget -q -O "$2" "$1"
	else
		return 1
	fi
}
add_pinephone_repo() {
	key=$ROOT/etc/pki/rpm-gpg/RPM-GPG-KEY-peacock-pinephone
	if [ ! -s "$key" ]; then
		tmp=$(mktemp 2>/dev/null || printf '/tmp/peacock-pinephone-key.%s' "$$")
		if ! fetch_url "$pinephone_repo/repodata/repomd.xml.key" "$tmp"; then
			rm -f "$tmp"
			bp_fail "could not download the PinePhone repo key"
		fi
		actual=$(sha256sum "$tmp" 2>/dev/null | awk '{print $1}')
		if [ "$actual" != "$pinephone_key_sha256" ]; then
			rm -f "$tmp"
			bp_fail "PinePhone repo key digest mismatch (got ${actual:-none})"
		fi
		mkdir -p "${key%/*}" || { rm -f "$tmp"; bp_fail "could not create the key directory"; }
		cp "$tmp" "$key" || { rm -f "$tmp"; bp_fail "could not install the PinePhone repo key"; }
		chmod 0644 "$key"
		rm -f "$tmp"
	fi
	repo_file=$ROOT/etc/zypp/repos.d/peacock-pinephone.repo
	mkdir -p "${repo_file%/*}" || bp_fail "could not create the zypp repo directory"
	cat > "$repo_file" <<EOF
[peacock-pinephone]
name=openSUSE PinePhone (Phosh)
enabled=1
autorefresh=1
baseurl=$pinephone_repo
priority=120
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-peacock-pinephone
EOF
	in_flavor rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-peacock-pinephone \
		|| bp_fail "could not import the PinePhone repo key"
}
if [ "$BP_DESKTOP_ID" = "phosh" ]; then
	bp_log "adding the PinePhone OBS repo for Phosh"
	add_pinephone_repo
fi

# First contact with the repos in a fresh rootfs: refresh metadata and take the repo signing keys
# non-interactively, otherwise every install stops on a key-trust prompt.
in_flavor zypper -n --gpg-auto-import-keys refresh || bp_fail "zypper refresh failed (network?)"
bp_progress 25

# The minimal flavor rootfs was assembled without Recommends, so systemd's `udev`
# recommendation was never pulled in. Without the udev daemon, logind never tags the DRM card
# master-of-seat (seat0 CanGraphical=no) and LightDM/SDDM waits forever with no greeter.
in_flavor zypper -n install udev || bp_fail "udev install failed (network?)"

bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
# NOTE: no --no-recommends. openSUSE patterns pull most of their content through Recommends, so
# suppressing them would "install" a desktop that is an empty metapackage.
# shellcheck disable=SC2086
in_flavor zypper -n install $hardware_pkgs $de_pkgs || bp_fail "desktop install failed (network?)"
for svc in NetworkManager bluetooth ModemManager; do
	in_flavor systemctl enable "$svc.service" >/dev/null 2>&1 ||
		bp_log "Could not enable $svc.service"
done
# Native-repo packages (catalog `native`) come after the distro set; native.sh has already added
# the signed PeacockOS repo + key.
if [ -n "$de_native" ]; then
	# shellcheck disable=SC2086
	in_flavor zypper -n install $de_native || bp_fail "native package install failed (network?)"
fi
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

if [ -n "$dm_pkg$dm_native" ]; then
	# shellcheck disable=SC2086
	in_flavor zypper -n install $dm_pkg $dm_native \
		|| bp_fail "login manager install failed (network?)"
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
