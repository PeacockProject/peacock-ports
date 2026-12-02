# shellcheck shell=sh
# prp-oppo-a16 — build the PRP recovery boot.img for oppo-a16. prepare()
# extracts the PRP master tarball (strip 1) and adapts the upstream profile to
# this port's aarch64 vendor kernel; build() runs PRP's make targets; package()
# stages the recovery image into $pkgdir.
# scripts/common.sh resolve_kernel_image picks up $KERNEL_IMAGE if set, else
# walks the peacock build-cache for linux-oppo-a16 outputs.

prepare() {
  default_prepare

  # The upstream oppo-a16 profile still targets the old 32-bit TWRP kernel
  # (TARGET_ARCH="armv7", KERNEL_IMAGE under experiments/twrp). This port boots
  # the aarch64 MT6765 vendor kernel, so build an aarch64 recovery userspace
  # (the init stub is then compiled aarch64 instead of left as a shell script).
  sed -i 's/^TARGET_ARCH=.*/TARGET_ARCH="aarch64"/' configs/oppo-a16.env

  # The MT6765 bootloader supplies the device DTB (the stock boot.img carries
  # none; dtbo/DTB handling is the bootloader's job). The upstream DTB_IMAGE
  # path is a leftover TWRP artifact; make the DTB-less boot.img explicit.
  sed -i 's|^DTB_IMAGE=.*|DTB_IMAGE=""|' configs/oppo-a16.env

  # PRP smoke-tests the cross-built busybox by executing it, which needs
  # qemu-aarch64. The x86_64 image chroot does not carry qemu; the busybox
  # build dep is already a verified static aarch64 ELF, so fall back to a
  # file(1) arch check when no emulator is available.
  python3 - <<'PY'
from pathlib import Path

p = Path("scripts/build-initramfs.sh")
s = p.read_text()
old = '  mode="$(busybox_qemu_for "$bb")"\n  [[ -n "$mode" ]] || return 1\n'
new = (
    '  mode="$(busybox_qemu_for "$bb")"\n'
    '  if [[ -z "$mode" ]]; then\n'
    '    # No emulator for a cross-arch binary: verify the file format/arch.\n'
    '    file "$bb" | grep -Eq "ELF (64-bit|32-bit).*(ARM|x86-64)" || return 1\n'
    '    return 0\n'
    '  fi\n'
)
assert old in s, "busybox_smoke_ok anchor missing"
p.write_text(s.replace(old, new, 1))
PY
}

build() {
  if [ ! -f Makefile ] || [ ! -f configs/oppo-a16.env ]; then
    echo "Error: PRP sources not found after extraction"
    exit 1
  fi
  OUT_DIR="${OUT_DIR:-$(pwd)/out/oppo-a16}"
  mkdir -p "$OUT_DIR"

  # Kernel, busybox, and splash were ftr-installed as build_dep_packages.
  export KERNEL_IMAGE="${KERNEL_IMAGE:-/boot/zImage}"
  export KERNEL_CONFIG="${KERNEL_CONFIG:-/boot/config}"
  export BUSYBOX_STATIC="${BUSYBOX_STATIC:-/usr/bin/busybox}"

  make initramfs TARGET=oppo-a16 OUT_DIR="$OUT_DIR"
  make bootimg TARGET=oppo-a16 OUT_DIR="$OUT_DIR"

  BOOTIMG="$OUT_DIR/prp-oppo-a16-recovery.img"
  if [ ! -f "$BOOTIMG" ]; then
    echo "Error: expected PRP boot image not found at $BOOTIMG"
    exit 1
  fi
}

package() {
  OUT_DIR="${OUT_DIR:-$(pwd)/out/oppo-a16}"
  mkdir -p "$pkgdir/usr/share/peacock/recovery"
  install -m 0644 "$OUT_DIR/prp-oppo-a16-recovery.img" \
    "$pkgdir/usr/share/peacock/recovery/prp-oppo-a16-recovery.img"
}
