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
# Provided by the runner: $ANS_desktop $ANS_dm, run_in_target, bp_log/bp_progress/bp_fail.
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

# Everything a graphical session needs regardless of which DE was picked. The Void DE metapackages
# do not pull an X server. elogind is Void's logind (seat/session management); without it neither
# SDDM nor a Plasma/GNOME session can claim the seat.
common_pkgs="xorg-server xorg-input-drivers xorg-video-drivers xorg-fonts mesa-dri \
dbus elogind polkit"

# kde5 exists but is now a transitional dummy package — use the real Plasma packages.
case "$ANS_desktop" in
	XFCE)         de_pkgs="xfce4 xfce4-terminal" ;;
	"KDE Plasma") de_pkgs="plasma-desktop plasma-workspace konsole dolphin" ;;
	GNOME|"GNOME Mobile") de_pkgs="gnome" ;;
	# Phosh and Plasma Mobile come from the PeacockOS native repo. Phosh is
	# paired with phoc (its compositor), the settings app and phrog (the
	# greetd greeter built for Phosh); Plasma Mobile pulls its own shell,
	# keyboard and applets from plasma-mobile's dependencies.
	Phosh)        de_pkgs="phosh phoc phosh-mobile-settings phrog squeekboard" ;;
	"Plasma Mobile") de_pkgs="plasma-mobile plasma-nano plasma-keyboard kf6-bluez-qt feedbackd" ;;
	# Sway is the mobile option that works without a GPU.
	Sway)         de_pkgs="sway swayidle swaylock swaybg foot" ;;
	*)            bp_fail "unknown desktop: $ANS_desktop" ;;
esac

case "${ANS_dm:-none}" in
	SDDM)    dm_pkg="sddm";                          dm_svc="sddm" ;;
	LightDM) dm_pkg="lightdm lightdm-gtk-greeter";   dm_svc="lightdm" ;;
	GDM)     dm_pkg="gdm";                           dm_svc="gdm" ;;
	none)    dm_pkg="";                              dm_svc="" ;;
	*)       bp_fail "unknown login manager: $ANS_dm" ;;
esac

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

bp_log "installing $ANS_desktop ${ANS_dm:+($ANS_dm)} — this downloads packages"
# shellcheck disable=SC2086
run_xbps xbps-install -Sy $common_pkgs $de_pkgs $dm_pkg \
	|| bp_fail "package install failed (network?)"
bp_progress 75

# dbus is needed by every DE here; udevd (device nodes for input/DRM) is already linked into the
# default runsvdir by the stock rootfs, so it isn't re-linked. Best-effort: a service directory
# that a given package version doesn't ship must not fail the whole install.
for svc in dbus; do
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

# daisy's GT917D reports raw coordinates in panel pixels (0..1079 x 0..2279) but its evdev axes
# advertise 0..4095, so Wayland/libinput maps taps to only the top-left quarter of the panel. Xorg
# sessions get a CalibrationMatrix from the device package; Wayland reads the equivalent udev
# property. Gate on the DT compatible so other Goodix devices keep the default calibration.
if grep -qa "xiaomi,daisy" /proc/device-tree/compatible 2>/dev/null; then
	cat > "$input_rules/99-peacock-daisy-touch.rules" <<'EOF'
# Goodix GT917D on daisy reports panel pixels but advertises 0..4095.
ACTION=="add|change", SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHSCREEN}=="1", ATTRS{name}=="Goodix Capacitive TouchScreen", ENV{LIBINPUT_CALIBRATION_MATRIX}="3.841 0 -0.0075 0 1.811 -0.0075"
EOF
	chmod 644 "$input_rules/99-peacock-daisy-touch.rules"
	bp_log "installed daisy touch calibration udev rule"
fi
bp_progress 90

# The DM is the one service whose absence would leave a graphical install with no way in, so this
# one IS fatal.
if [ -n "$dm_svc" ]; then
	run_in_target test -d "/etc/sv/$dm_svc" || bp_fail "$dm_pkg installed but /etc/sv/$dm_svc is missing"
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
fi
bp_progress 100
