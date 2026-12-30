# shellcheck shell=sh
# device-xiaomi-daisy — Xiaomi Mi A2 Lite device meta/quirk port. No source
# tarball, so prepare() is a no-op; package() stages the daisy seat-init
# OpenRC service, SDDM/Xorg config and session files into $pkgdir.

package() {
  mkdir -p \
      "$pkgdir/etc/init.d" \
      "$pkgdir/etc/X11/xinit/xinitrc.d" \
      "$pkgdir/etc/sddm.conf.d" \
      "$pkgdir/etc/runlevels/boot" \
      "$pkgdir/etc/runlevels/default" \
      "$pkgdir/etc/peacock/network" \
      "$pkgdir/usr/local/share/xsessions" \
      "$pkgdir/usr/local/share/wayland-sessions" \
      "$pkgdir/usr/bin" \
      "$pkgdir/usr/lib/peacock" \
      "$pkgdir/usr/lib/peacock/device/rootfs/etc/X11/xorg.conf.d" \
      "$pkgdir/usr/lib/peacock/device/rootfs/etc/udev/rules.d"

  cat > "$pkgdir/usr/bin/peacock-daisy-seat-init" <<'EOF'
#!/bin/sh
set -eu

# sddm/elogind won't start X until seat devices are visible.
if ! pidof udevd >/dev/null 2>&1; then
    /usr/sbin/udevd --daemon >/dev/null 2>&1 || true
fi

udevadm trigger --action=add >/dev/null 2>&1 || true
udevadm settle >/dev/null 2>&1 || true
exit 0
EOF
  chmod 0755 "$pkgdir/usr/bin/peacock-daisy-seat-init"

  cat > "$pkgdir/etc/init.d/peacock-daisy-seat-init" <<'EOF'
#!/sbin/openrc-run
description="Initialize udev seat devices for sddm on xiaomi-daisy"

command="/usr/bin/peacock-daisy-seat-init"

depend() {
    need localmount devfs
    after modules
    before sddm
}
EOF
  chmod 0755 "$pkgdir/etc/init.d/peacock-daisy-seat-init"

  ln -sf /etc/init.d/peacock-daisy-seat-init "$pkgdir/etc/runlevels/boot/peacock-daisy-seat-init"
  ln -sf /etc/init.d/peacock-daisy-seat-init "$pkgdir/etc/runlevels/default/peacock-daisy-seat-init"

  # Override builder-default SDDM settings for daisy:
  # - use Peacock phone theme
  # - disable Qt virtual keyboard plugin so only theme keyboard is shown
  cat > "$pkgdir/etc/sddm.conf.d/zz-peacock-daisy.conf" <<'EOF'
[General]
InputMethod=
GreeterEnvironment=QT_QUICK_BACKEND=software,QSG_RHI_BACKEND=software,QT_XCB_NO_XI2=1

[Theme]
Current=peacock-phone
EOF

  # Ensure an X11 session dbus bus exists on OpenRC/elogind boots.
  cat > "$pkgdir/etc/X11/xinit/xinitrc.d/90-peacock-dbus.sh" <<'EOF'
#!/bin/sh
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && command -v dbus-launch >/dev/null 2>&1; then
    eval "$(dbus-launch --sh-syntax --exit-with-session)"
fi
EOF
  chmod 0755 "$pkgdir/etc/X11/xinit/xinitrc.d/90-peacock-dbus.sh"

  # Force XFCE X11 session through dbus-run-session so xfce settings/xfconf
  # can reliably connect on OpenRC + elogind systems.
  cat > "$pkgdir/usr/local/share/xsessions/xfce.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Xfce Session
Comment=Use this session to run Xfce as your desktop environment
Exec=dbus-run-session -- startxfce4
TryExec=startxfce4
DesktopNames=XFCE
EOF

  # Hide Wayland session on daisy until compositor/runtime is shipped.
  cat > "$pkgdir/usr/local/share/wayland-sessions/xfce-wayland.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Xfce Session (Wayland)
Hidden=true
EOF

  # Flavor-facing touch calibration. These files go into the base-owned device
  # overlay, not the base's own /etc: peacock-init projects the overlay into the
  # active flavor (udev and Xorg both read it), so the quirk is defined once
  # here instead of in every distro blueprint.
  cat > "$pkgdir/usr/lib/peacock/device/rootfs/etc/X11/xorg.conf.d/40-peacock-daisy-touch.conf" <<'EOF'
Section "InputClass"
    Identifier "Peacock Daisy Touch Calibration"
    MatchProduct "Goodix Capacitive TouchScreen"
    MatchIsTouchscreen "on"
    Driver "libinput"
    Option "CalibrationMatrix" "3.841 0 -0.0075 0 1.811 -0.0075 0 0 1"
EndSection
EOF

  # Wayland/libinput reads the equivalent udev property. The GT917D reports raw
  # coordinates in panel pixels (0..1079 x 0..2279) while the kernel advertises
  # 0..4095 on both axes, so without this the pointer only reaches ~26% of the
  # width and ~56% of the height.
  cat > "$pkgdir/usr/lib/peacock/device/rootfs/etc/udev/rules.d/99-peacock-daisy-touch.rules" <<'EOF'
# Goodix GT917D on daisy reports panel pixels but advertises 0..4095.
ACTION=="add|change", SUBSYSTEM=="input", ENV{ID_INPUT_TOUCHSCREEN}=="1", ATTRS{name}=="Goodix Capacitive TouchScreen", ENV{LIBINPUT_CALIBRATION_MATRIX}="3.841 0 -0.0075 0 1.811 -0.0075"
EOF
  chmod 0644 \
    "$pkgdir/usr/lib/peacock/device/rootfs/etc/X11/xorg.conf.d/40-peacock-daisy-touch.conf" \
    "$pkgdir/usr/lib/peacock/device/rootfs/etc/udev/rules.d/99-peacock-daisy-touch.rules"

  # --- Wi-Fi MAC policy -----------------------------------------------------
  # daisy's wcn36xx has no DT local-mac-address; mac80211 leaves wlan0 at
  # 00:00:00:00:00:00 and IFF_UP fails with EADDRNOTAVAIL. The real per-device
  # address is vendor NV data in the persist partition. peacock-net invokes
  # this hook before bringing the interface up; if persist is wiped, derive a
  # stable locally-administered address from the eMMC CID.
  #
  # Every external tool goes through static busybox: the base deliberately has
  # no dynamic loader at OOBE time, so util-linux mount/umount (dynamic) fail
  # to exec and a bare `mount` silently degrades to the CID fallback MAC.
  cat > "$pkgdir/usr/lib/peacock/wifi-mac" <<'WIFIMAC'
#!/bin/sh
set -u
iface="${1:-wlan0}"

# peacock-net already self-heals the applet links before calling this, but
# keep the hook usable on its own.
[ -x /usr/sbin/peacock-busybox-links ] && /usr/sbin/peacock-busybox-links 2>/dev/null || true

cur=$(/usr/bin/busybox cat "/sys/class/net/$iface/address" 2>/dev/null || true)
case "$cur" in
	""|00:00:00:00:00:00) ;;
	*) exit 0 ;;
esac

normalize_mac() {
	mac=$(printf '%s' "${1:-}" | /usr/bin/busybox tr 'A-F' 'a-f' | /usr/bin/busybox tr -d '[:space:]')
	case "$mac" in
		??:??:??:??:??:??) hex=$(printf '%s' "$mac" | /usr/bin/busybox tr -d ':') ;;
		??-??-??-??-??-??) hex=$(printf '%s' "$mac" | /usr/bin/busybox tr -d '-') ;;
		????????????) hex="$mac" ;;
		*) return 1 ;;
	esac
	[ ${#hex} -eq 12 ] || return 1
	case "$hex" in
		*[!0-9a-f]*) return 1 ;;
		000000000000|ffffffffffff) return 1 ;;
		[0-9a-f][13579bdf]*) return 1 ;;
	esac
	printf '%s' "$hex" | /usr/bin/busybox sed 's/../&:/g; s/:$//'
}

mac_from_file() {
	[ -r "$1" ] || return 1
	hex=$(/usr/bin/busybox xxd -p -s "${2:-0}" -l 6 "$1" 2>/dev/null | /usr/bin/busybox tr -d '\n')
	[ ${#hex} -eq 12 ] || return 1
	normalize_mac "$hex"
}

# daisy persist is a small ext4 partition; the A/B slots are p49/p50. Prefer
# udev/by-name links when present, then the fixed slots.
mnt=/run/peacock/persist
/usr/bin/busybox mkdir -p "$mnt" 2>/dev/null || true
dev=""
for d in /dev/disk/by-partlabel/persist /dev/block/by-name/persist /dev/mmcblk0p49 /dev/mmcblk0p50; do
	[ -b "$d" ] || continue
	dev=$(/usr/bin/busybox readlink -f "$d" 2>/dev/null || printf '%s' "$d")
	break
done

mac=""
mounted=0
if [ -n "$dev" ]; then
	if /usr/bin/busybox mount -o ro "$dev" "$mnt" 2>/dev/null; then
		mounted=1
	else
		mp=$(/usr/bin/busybox grep -m1 "^$dev " /proc/mounts 2>/dev/null | /usr/bin/busybox cut -d' ' -f2)
		[ -n "$mp" ] && { mnt=$mp; mounted=1; }
	fi
fi
if [ "$mounted" = 1 ]; then
	for f in wlan_bt/wlan.mac wlan_mac.bin; do
		mac=$(mac_from_file "$mnt/$f" 0 2>/dev/null || true)
		[ -n "$mac" ] && break
	done
	[ "$mnt" = /run/peacock/persist ] && /usr/bin/busybox umount "$mnt" 2>/dev/null || true
fi

if [ -z "$mac" ]; then
	seed=$(/usr/bin/busybox tr -d '\000' < /sys/block/mmcblk0/device/cid 2>/dev/null || true)
	[ -n "$seed" ] || seed=$(/usr/bin/busybox cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)
	[ -n "$seed" ] || exit 0
	hex=$(printf '%s' "$seed" | /usr/bin/busybox sha256sum 2>/dev/null | /usr/bin/busybox cut -c1-10)
	[ ${#hex} -eq 10 ] || exit 0
	mac="02:$(printf '%s' "$hex" | /usr/bin/busybox sed 's/../&:/g; s/:$//')"
fi

[ -n "$mac" ] && /usr/bin/busybox ip link set dev "$iface" address "$mac" 2>/dev/null || true
exit 0
WIFIMAC
  chmod 0755 "$pkgdir/usr/lib/peacock/wifi-mac"

  # Module order is load-bearing: wcnss_ctrl before wcn36xx, and the PIL last
  # (loading it boots WCNSS; the cold-boot handshake needs wcnss_ctrl up).
  cat > "$pkgdir/etc/peacock/network/wifi-modules" <<'EOF'
qrtr qrtr_smd qmi_helpers qcom_common qcom_pil_info qcom_sysmon wcnss_ctrl cfg80211 libarc4 mac80211 wcn36xx qcom_wcnss_pil
EOF

  overlay="$pkgdir/usr/lib/peacock/device/rootfs"
  install -Dm755 hardware-init "$pkgdir/usr/lib/peacock/device/hardware-init"
  install -Dm755 bt-address "$overlay/usr/lib/peacock/daisy-bt-address"
  install -Dm644 bluetooth.conf "$overlay/etc/systemd/system/bluetooth.service.d/peacock-daisy.conf"
  install -Dm644 modem.conf "$overlay/etc/systemd/system/ModemManager.service.d/peacock-daisy.conf"
  install -Dm644 kwin-gles.conf "$overlay/etc/systemd/user/plasma-kwin_wayland.service.d/90-peacock-gles.conf"
  for file in xiaomi-daisy.conf HiFi.conf; do
    install -Dm644 "$file" "$overlay/usr/share/alsa/ucm2/conf.d/xiaomi-daisy/$file"
  done
}
