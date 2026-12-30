#!/bin/sh
# Void desktop+DM stage. Installs the chosen desktop and login manager INTO the flavor
# (run_in_target = chroot $ROOT) with the flavor's own xbps, then enables the services the runit
# way so they come up on the boot after the OOBE finishes.
#
# "Enabling" a service on Void is not a command — there is no rc-update or systemctl equivalent.
# runsvdir supervises exactly the directory /etc/runit/runsvdir/default/, so enabling a service
# means symlinking /etc/sv/<svc> into it, and that is all this script does. The symlink is created
# with `ln -sf` against the FLAVOR's own path names (not $ROOT-prefixed) via run_in_target, so the
# link target is correct from inside the guest.
#
# Provided by the runner: $BP_DESKTOP_* / $BP_DM_* (resolved catalog selection),
# run_in_target, bp_log/bp_progress/bp_fail.
set -u

[ -z "${BP_DESKTOP_ID:-}" ] && { bp_log "no desktop selected — console only"; exit 0; }

# Hardware-accelerated desktops are gated by the signed blueprint's [capabilities]
# accel probe, which the UI uses to hide them. Re-check here so a direct or stale
# answer cannot install a session that needs a GPU this kernel does not provide.
case " ${BP_DESKTOP_REQUIRES:-} " in
	*" accel "*) [ "${BP_CAP_ACCEL:-${cap_accel:-0}}" = "1" ] \
		|| bp_fail "$BP_DESKTOP_LABEL needs hardware acceleration (no DRM render node)" ;;
esac

# Everything a graphical session needs regardless of which DE was picked. The Void DE metapackages
# do not pull an X server. elogind is Void's logind (seat/session management); without it neither
# SDDM nor a Plasma/GNOME session can claim the seat.
common_pkgs="xorg-server xorg-input-drivers xorg-video-drivers xorg-fonts mesa-dri \
dbus elogind polkit"

# Package sets come from the shared catalog. kde5 exists but is now a transitional dummy package —
# the catalog uses the real Plasma packages. Void's Phosh stack, and Plasma Mobile's shell +
# feedbackd, come from the PeacockOS native repo (`native` in the catalog); the rest is upstream.
# Install desktop hardware support even when every optional app is deselected.
hardware_pkgs="NetworkManager wpa_supplicant ModemManager alsa-pipewire alsa-ucm-conf bluez upower pipewire wireplumber alsa-utils"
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

# xbps's libfetch has no read timeout: if the mirror or Wi-Fi drops mid-package it can wait forever
# on a partial download. Watch the .part file and reconnect when it stops growing. Completed
# packages stay in /var/cache/xbps, so each retry keeps all prior progress. During unpack/configure
# there is no .part file, so the watchdog stays out of the way. Call chroot directly instead of
# run_in_target so $! is the xbps PID the watchdog has to signal (run_in_target would add a shell).
run_xbps() {
	tries=0
	while [ "$tries" -lt 6 ]; do
		tries=$((tries + 1))
		chroot "$ROOT" "$@" &
		pid=$!
		stalled=0
		last=0
		while :; do
			sleep 15
			# A finished child stays a zombie until wait(), so kill -0 is not enough.
			state=$(cat "/proc/$pid/stat" 2>/dev/null) || break
			case "$state" in *") Z "*) break ;; esac
			part=$(ls -l "$ROOT"/var/cache/xbps/*.part 2>/dev/null | awk '{s += $5} END {print s + 0}')
			if [ "$part" -gt 0 ]; then
				if [ "$part" = "$last" ]; then
					stalled=$((stalled + 1))
				else
					stalled=0
					last=$part
				fi
				if [ "$stalled" -ge 8 ]; then
					bp_log "download stalled for 2 minutes — reconnecting"
					kill "$pid" 2>/dev/null
					sleep 2
					kill -9 "$pid" 2>/dev/null
					break
				fi
			else
				stalled=0
				last=0
			fi
		done
		wait "$pid" 2>/dev/null
		rc=$?
		[ "$rc" -eq 0 ] && return 0
		[ "$tries" -lt 6 ] && bp_log "package step interrupted — retrying ($tries/6)"
		sleep 3
	done
	return 1
}

bp_progress 10
# The dated container rootfs can predate the current repo, and an old xbps then refuses every
# install with "The 'xbps' package must be updated". Refresh the package manager itself first;
# on a current rootfs this is a no-op.
bp_log "refreshing the Void package manager"
run_xbps xbps-install -Suy xbps || bp_fail "xbps self-update failed (network?)"
bp_progress 20

# Void does not support partial upgrades, and the flavor base is a dated rootfs snapshot, so
# installing new packages against a much newer repo can pull mismatched libraries. Update the whole
# system first. Retries are cheap: xbps skips what is already current.
bp_log "updating the Void base — this downloads packages"
run_xbps xbps-install -Syu || bp_fail "system update failed (network?)"
bp_progress 40

bp_log "installing ${BP_DESKTOP_LABEL}${BP_DM_LABEL:+ ($BP_DM_LABEL)} — this downloads packages"
# shellcheck disable=SC2086
run_xbps xbps-install -Sy $common_pkgs $hardware_pkgs $de_pkgs $dm_pkg \
	|| bp_fail "package install failed (network?)"
# Native-repo packages (catalog `native`) come after the distro set; native.sh has already added
# the signed PeacockOS repo + key.
if [ -n "$de_native$dm_native" ]; then
	# shellcheck disable=SC2086
	run_xbps xbps-install -Sy $de_native $dm_native \
		|| bp_fail "native package install failed (network?)"
fi
bp_progress 75

# dbus is needed by every DE here; udevd (device nodes for input/DRM) is already linked into the
# default runsvdir by the stock rootfs, so it isn't re-linked. Best-effort: a service directory
# that a given package version doesn't ship must not fail the whole install.
for svc in dbus NetworkManager bluetoothd ModemManager; do
	if run_in_target test -d "/etc/sv/$svc"; then
		run_in_target ln -sf "/etc/sv/$svc" "/etc/runit/runsvdir/default/$svc" \
			|| bp_log "note: could not enable $svc"
	else
		bp_log "note: no '$svc' runit service to enable"
	fi
done
# udev coldplug on every boot. Void's stage-1 02-udev.sh returns early when the guest is marked as
# a container (peacock-init exports container=peacock), and the supervised udevd service then
# replaces the stage-1 daemon anyway. Without this replay, /dev/null stays 0600 and elogind's
# seat0 has no DRM/input devices, so dbus/SDDM fail before a graphical session can start. This is
# deliberately installed here as well as in prep-base.sh: the flavor archive or the install
# blueprint baked into an older PRP image can predate the prep-base fix, while this OOBE stage
# always runs from the signed blueprint the device just fetched.
coldplug_dir="$ROOT/etc/sv/peacock-udev-coldplug"
mkdir -p "$coldplug_dir" "$ROOT/etc/runit/runsvdir/default"
cat > "$coldplug_dir/run" <<'EOF'
#!/bin/sh
exec 2>&1

# Wait for the supervised daemon (the stage-1 instance is about to be replaced),
# then replay add events twice so the second round always reaches the new daemon.
export SVDIR=/var/service
i=0
while [ "$i" -lt 30 ]; do
	sv status udevd 2>/dev/null | grep -q '^run:' && break
	i=$((i + 1))
	sleep 1
done
mkdir -p /run/peacock
for round in 1 2; do
	udevadm trigger --action=add --type=subsystems 2>/dev/null || true
	udevadm trigger --action=add --type=devices 2>/dev/null || true
	udevadm settle --timeout=30 2>/dev/null || true
	sleep 1
done
: > /run/peacock/udev-coldplug-done 2>/dev/null || true
while :; do sleep 3600; done
EOF
chmod 755 "$coldplug_dir/run"
ln -sf /etc/sv/peacock-udev-coldplug "$ROOT/etc/runit/runsvdir/default/peacock-udev-coldplug"
bp_log "installed udev coldplug service"

# Void's elogind 70-uaccess.rules only tags joysticks, so touchscreens, keyboards and mice never
# get uaccess or seat tags. Even with the device nodes present, the session user cannot open
# /dev/input/event* and libinput reports "no input devices". 72- runs after 71-seat.rules and
# before 73-seat-late.rules, which applies the ACL for the active session.
input_rules="$ROOT/etc/udev/rules.d"
mkdir -p "$input_rules"
cat > "$input_rules/72-peacock-input-seat.rules" <<'EOF'
# Tag input devices for the active seat. Void's elogind uaccess rules only
# cover joysticks; without this, touchscreens and keyboards stay root:input
# and the graphical session cannot open them.
SUBSYSTEM=="input", ENV{ID_INPUT}=="1", ENV{ID_SEAT}=="", ENV{ID_SEAT}="seat0", TAG+="uaccess", TAG+="seat"
EOF
chmod 644 "$input_rules/72-peacock-input-seat.rules"
bp_log "installed input seat/uaccess udev rule"

bp_progress 90

# The DM is the one service whose absence would leave a graphical install with no way in, so this
# one IS fatal.
if [ -n "$dm_svc" ]; then
	run_in_target test -d "/etc/sv/$dm_svc" || bp_fail "$BP_DM_LABEL installed but /etc/sv/$dm_svc is missing"
	run_in_target ln -sf "/etc/sv/$dm_svc" "/etc/runit/runsvdir/default/$dm_svc" \
		|| bp_fail "could not enable $dm_svc (runit)"
	bp_log "enabled $dm_svc"

	# runsvdir starts every service concurrently, so without this SDDM would race the
	# coldplug. Void's sddm/run sources /etc/sv/sddm/conf immediately before exec'ing
	# sddm, which is the only supported hook; wait there for the coldplug marker. Bound
	# the wait so a broken coldplug delays but never blocks the login manager.
	if [ "$dm_svc" = "sddm" ]; then
		sddm_conf="$ROOT/etc/sv/sddm/conf"
		if [ -f "$sddm_conf" ] && grep -q 'peacock-udev-coldplug-done' "$sddm_conf"; then
			:
		else
			cat >> "$sddm_conf" <<'EOF'

# peacock: wait for udev coldplug before starting the greeter
i=0
while [ ! -e /run/peacock/udev-coldplug-done ] && [ "$i" -lt 60 ]; do
	i=$((i + 1))
	sleep 1
done
EOF
		fi
	fi
	# Release only after the coldplug wait. Use the distro's conf hook if
	# supported, otherwise launch the original run script from its own cwd.
	service="$ROOT/etc/sv/$dm_svc"
	if grep -Eq '^[[:space:]]*\.[[:space:]]+([^ ]*/)?conf([[:space:]]|$)' "$service/run" || [ "$dm_svc" = sddm ]; then
		if ! grep -qs 'peacock/release-display' "$service/conf"; then
			cat >> "$service/conf" <<'EOF'

if [ -r /run/peacock/release-display ]; then
    /bin/sh /run/peacock/release-display || :
fi
EOF
		fi
	else
		wrapper="/etc/sv/peacock-$dm_svc"
		mkdir -p "$ROOT$wrapper"
		cat > "$ROOT$wrapper/run" <<EOF
#!/bin/sh
if [ -r /run/peacock/release-display ]; then
    /bin/sh /run/peacock/release-display || :
fi
cd /etc/sv/$dm_svc || exit 1
exec ./run
EOF
		chmod 755 "$ROOT$wrapper/run"
		run_in_target ln -sfn "$wrapper" "/etc/runit/runsvdir/default/$dm_svc"
	fi
	mkdir -p "$ROOT/etc/peacock"
	: > "$ROOT/etc/peacock/splash-runit"
fi
bp_progress 100
