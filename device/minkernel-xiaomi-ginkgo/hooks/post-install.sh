#!/bin/sh
# minkernel-xiaomi-ginkgo post-install: flash the MK chainloader boot.img to the boot
# partition. PRP-GATED — only flashes when PRP resolved + exported the target
# (PEACOCK_BOOT_DEV); off-device installs just stage the image (no-op).
set -u

img="${FEATHER_PREFIX:-}/usr/share/peacock/bootloaders/mk-ginkgo-boot.img"
[ -f "$img" ] || img="/usr/share/peacock/bootloaders/mk-ginkgo-boot.img"

dev="${PEACOCK_BOOT_DEV:-}"
if [ -z "$dev" ] || [ ! -b "$dev" ]; then
	echo "minkernel-xiaomi-ginkgo: no flash target (PEACOCK_BOOT_DEV unset) — image staged, not flashing"
	exit 0
fi
[ -f "$img" ] || { echo "minkernel-xiaomi-ginkgo: image not found: $img" >&2; exit 1; }

echo "minkernel-xiaomi-ginkgo: flashing $img -> $dev"
DD=dd; command -v dd >/dev/null 2>&1 || DD="busybox dd"
$DD if="$img" of="$dev" bs=4096 conv=fsync 2>/dev/null || { echo "minkernel-xiaomi-ginkgo: dd failed" >&2; exit 1; }
sync
echo "minkernel-xiaomi-ginkgo: flashed boot.img to $dev"
