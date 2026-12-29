#!/bin/sh
# Bring up the PeacockOS USB link before flavor entry. PID 1 and OOBE both
# call this script. Use BusyBox directly because early boot lacks applet links.
BB=/usr/bin/busybox
LOG=/run/peacock-netdbg.log
exec >>"$LOG" 2>&1
echo "=== peacock-netdbg ==="

# PID 1 and OOBE can start this concurrently. Keep the lock out of udhcpd.
exec 9>/run/peacock-netdbg.lock
$BB flock -n 9 || exit 0

# WebUSB connects to the phone’s own USB address via loopback before pairing.
$BB ip link set lo up || $BB ifconfig lo 127.0.0.1 netmask 255.0.0.0 up ||
  echo "warning: loopback unavailable, WebUSB setup may fail"

# Match Linux g_ffs with CONFIG_USB_FUNCTIONFS_RNDIS. The shared
# FunctionFS VID/PID avoids Samsung's VID-specific Windows bus driver.
# EF/02/01 tells Windows to group RNDIS using its interface association.
set_usb_identity() {
  case "$2" in
    webusb) set -- "$1" 0x1d6b 0x0105 0x0104 0xef 0x02 0x01 ;;
    *)      set -- "$1" 0x04e8 0x6863 0x0100 0 0 0 ;;
  esac
  printf '%s' "$2" > "$1/idVendor" &&
    printf '%s' "$3" > "$1/idProduct" &&
    printf '%s' "$4" > "$1/bcdDevice" &&
    printf '%s' "$5" > "$1/bDeviceClass" &&
    printf '%s' "$6" > "$1/bDeviceSubClass" &&
    printf '%s' "$7" > "$1/bDeviceProtocol"
}

G=/sys/kernel/config/usb_gadget/peacock
$BB mkdir -p /sys/kernel/config 2>/dev/null
$BB mountpoint -q /sys/kernel/config 2>/dev/null || $BB mount -t configfs configfs /sys/kernel/config 2>/dev/null
[ -d /sys/kernel/config/usb_gadget ] || { echo "kernel has no USB gadget configfs — cannot bring up RNDIS"; exit 1; }

# The controller may probe after PID 1 has started.
for t in 1 2 3 4 5; do
  UDC=$($BB ls /sys/class/udc 2>/dev/null | $BB head -1)
  [ -n "$UDC" ] && break
  $BB sleep 1
done
[ -n "$UDC" ] || { echo "no UDC found"; exit 1; }

if [ -z "$($BB cat "$G/UDC" 2>/dev/null)" ]; then
  $BB mkdir -p "$G/strings/0x409" "$G/configs/c.1/strings/0x409" "$G/functions/rndis.usb0"
  set_usb_identity "$G" rndis || exit 1
  printf Peacock   > "$G/strings/0x409/manufacturer"
  printf PeacockOS > "$G/strings/0x409/product"
  printf peacock   > "$G/strings/0x409/serialnumber"
  printf PeacockOS > "$G/configs/c.1/strings/0x409/configuration"
  printf 120       > "$G/configs/c.1/MaxPower"
  printf 02:1A:11:00:00:01 > "$G/functions/rndis.usb0/dev_addr"
  printf 02:1A:11:00:00:02 > "$G/functions/rndis.usb0/host_addr"
  $BB ln -snf "$G/functions/rndis.usb0" "$G/configs/c.1/rndis.usb0" 2>/dev/null
  # Preserve RNDIS on kernels or controllers without FunctionFS capacity.
  webpid=""
  if [ -x "/sbin/peacock-webusb" ] && $BB mkdir -p "$G/functions/ffs.peacock" /dev/ffs-peacock &&
      $BB mount -t functionfs peacock /dev/ffs-peacock; then
    /sbin/peacock-webusb </dev/null >/dev/null 2>&1 9>&- &
    webpid=$!
    for retry in 1 2 3 4 5 6 7 8 9 10; do
      [ -e /dev/ffs-peacock/ep2 ] && break
      $BB sleep 0.1
    done
    if [ -e /dev/ffs-peacock/ep2 ] &&
        $BB ln -s "$G/functions/ffs.peacock" "$G/configs/c.1/ffs.peacock"; then
      # Keep the legacy RNDIS-only identity out of the composite path.
      set_usb_identity "$G" webusb || exit 1
      # Advertise RNDIS and WinUSB on separate child devices.
      os="$G/os_desc"
      { [ -d "$os" ] &&
          printf RNDIS > "$G/functions/rndis.usb0/os_desc/interface.rndis/compatible_id" &&
          printf 5162001 > "$G/functions/rndis.usb0/os_desc/interface.rndis/sub_compatible_id" &&
          printf MSFT100 > "$os/qw_sign" &&
          printf 0xcd > "$os/b_vendor_code" &&
          { [ -L "$os/c.1" ] || $BB ln -s "$G/configs/c.1" "$os/c.1"; } &&
          printf 1 > "$os/use"; } || echo "Microsoft USB descriptors unavailable" >&2
    fi
  fi
  if ! printf '%s' "$UDC" > "$G/UDC"; then
    if [ -L "$G/os_desc/c.1" ]; then
      printf 0 > "$G/os_desc/use"
      $BB rm -f "$G/os_desc/c.1"
    fi
    set_usb_identity "$G" rndis || exit 1
    $BB rm -f "$G/configs/c.1/ffs.peacock"
    [ -z "$webpid" ] || kill "$webpid" 2>/dev/null || true
    printf '%s' "$UDC" > "$G/UDC" || { echo "UDC bind failed"; exit 1; }
  fi
  echo "gadget bound to $UDC"
fi

# Device-side IP on the gadget net interface (usb0/rndis0/...).
IFACE=""
for t in 1 2 3 4 5; do
  IFACE=$($BB ls /sys/class/net 2>/dev/null | $BB grep -E '^(usb|rndis)' | $BB head -1)
  [ -n "$IFACE" ] && break
  $BB sleep 1
done
[ -n "$IFACE" ] || IFACE=usb0
$BB ip addr replace 172.16.42.1/24 dev "$IFACE" || exit 1
$BB ip link set "$IFACE" up || exit 1
echo "iface=$IFACE ip=172.16.42.1"

# DHCP so the USB host auto-gets an address (static 172.16.42.x on the host works too).
PIDFILE=/run/peacock-netdbg-udhcpd.pid
if [ -s "$PIDFILE" ] && kill -0 "$($BB cat "$PIDFILE")" 2>/dev/null; then
  echo "DHCP already running"
else
  $BB mkdir -p /var/lib/misc 2>/dev/null; $BB touch /var/lib/misc/udhcpd.leases 2>/dev/null
  printf 'pidfile %s\nstart 172.16.42.20\nend 172.16.42.100\ninterface %s\noption subnet 255.255.255.0\noption lease 86400\n' "$PIDFILE" "$IFACE" > /run/peacock-netdbg-udhcpd.conf
  $BB udhcpd /run/peacock-netdbg-udhcpd.conf 9>&- || exit 1
fi
echo "udhcpd up"
