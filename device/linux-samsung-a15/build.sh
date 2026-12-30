# shellcheck shell=sh
# linux-samsung-a15 — Samsung's MT6789 vendor kernel for the Galaxy A15 4G.
#
# This is a GKI kernel, so it differs from the other kernel ports:
#   * Clocks, pinctrl, USB, UFS and display are all modules. The kernel image
#     alone cannot reach USB or storage, so kernel and modules ship together and
#     PRP loads the early ones itself.
#   * It is built with the vendor's clang, with LTO and CFI. GCC cannot do that.
#   * One kernel serves both the OS and PRP.
#
# The Wi-Fi drivers live outside the kernel tree, in vendor/mediatek/kernel_modules,
# and are built after it. Bluetooth, GPS and GPU drivers are there too, not built yet.

# peacock_tidy runs --strip-unneeded, which can drop __cfi_check. The module
# loader looks that symbol up by name. modules_install strips debug info instead.
no_strip=1

KDIR="kernel-5.10"
CONFIGS="arch/arm64/configs"
DTS="mediatek"
# board revision range -> overlay, from dtbo-hw_rev / dtbo-hw_rev_end in each DTS
OVERLAYS="00:0:3 04:4:4 05:5:32"

# Everything is passed on the command line so the harness's GCC cross
# environment cannot leak in. CROSS_COMPILE only names clang's target here.
# link-vmlinux.sh calls $PYTHON, and the sandbox only has python3.
kmake() {
  make -C "$KDIR" O="$OUT" \
    ARCH=arm64 LLVM=1 LLVM_IAS=1 \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_COMPAT= \
    HOSTCC=gcc HOSTCXX=g++ HOSTLD=ld HOSTAR=ar \
    KCFLAGS=-D__ANDROID_COMMON_KERNEL__ \
    PYTHON=python3 \
    "$@"
}

# Wi-Fi: wmt_drv powers the radio, wmt_chrdev_wifi is its switch (/dev/wmtWifi), and
# wlan_drv_gen4m_6789 is the network driver. The options are the ones in the vendor's
# Android.mk files. Each module needs the symbols of the ones before it, hence the order.
CONN="vendor/mediatek/kernel_modules/connectivity"
CONN_MODULES="common wlan/adaptor wlan/core/gen4m"

conn_make() {  # folder, make arguments
  dir="$1"; shift
  case "$dir" in
    common)
      set -- "$@" MTK_PLATFORM_WMT=mt6789 TARGET_BOARD_PLATFORM_WMT=mt6789 ;;
    wlan/adaptor)
      set -- "$@" MODULE_NAME=wmt_chrdev_wifi CONNAC_VER= ;;
    wlan/core/gen4m)
      set -- "$@" MODULE_NAME=wlan_drv_gen4m_6789 WLAN_CHIP_ID=6789 \
        MTK_COMBO_CHIP=SOC2_1X1 CONFIG_MTK_COMBO_WIFI_HIF=axi WIFI_IP_SET=1 \
        MTK_ANDROID_WMT=y MTK_ANDROID_EMI=y MTK_WLAN_SERVICE=yes ;;
  esac
  kmake M="$TOP/$CONN/$dir" TARGET_BUILD_VARIANT=user \
    KBUILD_EXTRA_SYMBOLS="$conn_symbols" "$@"
}

build_connectivity() {
  conn_symbols=""
  for d in $CONN_MODULES; do
    conn_make "$d" -j"${jobs:-1}" modules
    conn_symbols="$conn_symbols $TOP/$CONN/$d/Module.symvers"
  done
}

# Every setting in the fragment must survive olddefconfig. A dependency that
# silently drops one costs a debug cycle on a phone with no visible console.
check_config() {
  bad=""
  while IFS= read -r line; do
    case "$line" in
      CONFIG_*=*)
        grep -qxF "$line" "$OUT/.config" || bad="$bad
  want: $line" ;;
      "# CONFIG_"*" is not set")
        sym="${line#\# }"; sym="${sym%% *}"
        ! grep -q "^${sym}=" "$OUT/.config" || bad="$bad
  want: $line" ;;
    esac
  done < "$srcdir/peacock.config"
  [ -z "$bad" ] || peacock_die "kernel config lost settings:$bad"
}

build() {
  TOP="$(pwd)"
  OUT="$TOP/out"
  CLANG="$(pwd)/prebuilts/clang/host/linux-x86/clang-r416183b/bin"
  [ -x "$CLANG/clang" ] || peacock_die "bundled clang not found: $CLANG"
  PATH="$CLANG:$PATH"; export PATH
  # The harness exports these for GCC cross builds.
  unset CROSS_COMPILE ARCH CC LD AR NM STRIP OBJCOPY CFLAGS LDFLAGS
  mkdir -p "$OUT"

  # Same order as the vendor build, then ours last so it wins.
  (
    cd "$KDIR" &&
    ARCH=arm64 scripts/kconfig/merge_config.sh -m -O "$OUT" \
      "$CONFIGS/gki_defconfig" \
      "$CONFIGS/a15_00_defconfig" \
      kernel/configs/entry_level.config \
      "$srcdir/peacock.config"
  ) || peacock_die "merging the kernel config failed"
  kmake olddefconfig
  check_config

  kmake -j"${jobs:-1}" Image.gz modules
  build_connectivity
  kmake "$DTS/mt6789.dtb"
  for o in $OVERLAYS; do
    kmake "$DTS/a15/a15_eur_open_w00_r${o%%:*}.dtb"
  done
}

package() {
  boot="$pkgdir/boot"
  dtb="$OUT/arch/arm64/boot/dts/$DTS"
  mkdir -p "$boot/dtbs/$DTS"

  install -m 0644 "$OUT/arch/arm64/boot/Image.gz" "$boot/zImage"
  install -m 0644 "$OUT/.config" "$boot/config"
  install -m 0644 "$dtb/mt6789.dtb" "$boot/dtbs/$DTS/mt6789.dtb"

  # Samsung's bootloader reads the DTB and overlays as Android DT tables and
  # picks the overlay by board revision (custom0..custom1).
  mkdtboimg create "$boot/dtb.img" --page_size=2048 "$dtb/mt6789.dtb"
  set --
  for o in $OVERLAYS; do
    range="${o#*:}"
    set -- "$@" "$dtb/a15/a15_eur_open_w00_r${o%%:*}.dtb" \
      "--custom0=${range%%:*}" "--custom1=${range##*:}"
  done
  mkdtboimg create "$boot/recovery_dtbo.img" --page_size=2048 "$@"

  kmake INSTALL_MOD_PATH="$pkgdir/usr" INSTALL_MOD_STRIP=1 modules_install
  for d in $CONN_MODULES; do
    conn_make "$d" INSTALL_MOD_PATH="$pkgdir/usr" INSTALL_MOD_STRIP=1 modules_install
  done
  for d in "$pkgdir"/usr/lib/modules/*; do
    rm -f "$d/build" "$d/source"
  done

  for f in zImage config dtb.img recovery_dtbo.img; do
    [ -s "$boot/$f" ] || peacock_die "staged $f is empty"
  done
  # Without the first two PRP has no USB and the phone looks dead.
  for m in musb_main mtk-pmic-wrap wmt_drv wmt_chrdev_wifi wlan_drv_gen4m_6789; do
    find "$pkgdir/usr/lib/modules" -name "$m.ko" | grep -q . ||
      peacock_die "required module missing: $m.ko"
  done
}
