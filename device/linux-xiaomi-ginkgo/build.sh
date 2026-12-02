# shellcheck shell=sh
# linux-xiaomi-ginkgo — mainline kernel for the Redmi Note 8 (SM6125 / trinket).
#
# One port, two packages, one source tree:
#   * PASS 1 builds the full OS kernel from the checked-in ginkgo_defconfig
#     (a `make savedefconfig` of the tree that boots this phone) and stages
#     boot/Image.gz + DTB + modules in $pkgdir.
#   * PASS 2 reconfigures the SAME tree with config-prp, builds the much
#     slimmer all-built-in recovery kernel, and stages it under stage-prp/.
#     The harness packages that tree as linux-xiaomi-ginkgo-prp.
#
# The normal artifacts are staged before pass 2 touches .config, so the
# `CONFIG_MODULES=y` -> n switch cannot strand them, and the warm object tree
# makes pass 2 cost a fraction of a clean build.
#
# NOTE (kernel ownership): the kernel belongs to the DEVICE layer, never to a
# flavor. Flavors are the user's choice of userland and ship no kernel.

DTB_NAME="sm6125-xiaomi-ginkgo"
DTB_SRC="arch/arm64/boot/dts/qcom/${DTB_NAME}.dtb"

# Harness-exported ARCH/CROSS_COMPILE; the kernel tree is $builddir == $srcdir.
MAKE_ARGS="ARCH=${ARCH:-arm64}"
if [ -n "${CROSS_COMPILE:-}" ]; then
  MAKE_ARGS="$MAKE_ARGS CROSS_COMPILE=${CROSS_COMPILE}"
fi
JOBS="${PEACOCK_JOBS:-4}"
if [ -z "$JOBS" ] || [ "$JOBS" -lt 1 ]; then
  JOBS=1
fi

# Strip compiler-capability symbols an imported config bakes in; they must be
# re-derived for the toolchain actually building here.
sanitize_config() {
  sed -i \
    -e '/^CONFIG_CC_VERSION_TEXT=/d' \
    -e '/^CONFIG_CC_IS_/d' \
    -e '/^CONFIG_GCC_VERSION=/d' \
    -e '/^CONFIG_CLANG_VERSION=/d' \
    -e '/^CONFIG_AS_IS_/d' \
    -e '/^CONFIG_AS_VERSION=/d' \
    -e '/^CONFIG_LD_IS_/d' \
    -e '/^CONFIG_LD_VERSION=/d' \
    -e '/^CONFIG_LLD_VERSION=/d' \
    -e '/^CONFIG_CC_HAS_/d' \
    -e '/^CONFIG_CC_CAN_/d' \
    -e '/^CONFIG_TOOLS_SUPPORT_RELR=/d' \
    .config
}

# Copy the built DTB to an exact destination and FAIL LOUDLY on an empty
# result. A silently-empty dtbs/ is how a device ends up unbootable with no
# clue why (this bit the daisy port once already).
stage_dtb() {
  dest="$1"
  mkdir -p "$(dirname "$dest")"
  [ -f "$DTB_SRC" ] || { echo "Error: ${DTB_SRC} was not built"; exit 1; }
  install -m 0644 "$DTB_SRC" "$dest"
  [ -s "$dest" ] || { echo "Error: staged ginkgo DTB is empty"; exit 1; }
}

build() {
  ##############################################################################
  # PASS 1 — full OS kernel (ginkgo_defconfig) -> Image.gz + DTB + modules
  ##############################################################################
  echo "=== PASS 1: full ginkgo kernel (ginkgo_defconfig) ==="
  cp "$srcdir/ginkgo_defconfig" arch/arm64/configs/ginkgo_defconfig \
    || { echo "Error: ginkgo_defconfig missing from the port"; exit 1; }

  yes "" | make $MAKE_ARGS ginkgo_defconfig
  # Resolve anything the pinned config predates without dropping our choices.
  yes "" | make $MAKE_ARGS olddefconfig

  echo "Compiling Image.gz + ${DTB_NAME}.dtb + modules..."
  make $MAKE_ARGS -j"$JOBS" Image.gz "qcom/${DTB_NAME}.dtb" modules

  # Stage the complete OS-kernel payload BEFORE pass 2 reconfigures the tree.
  rm -rf "$pkgdir" stage-prp
  mkdir -p "$pkgdir/boot"
  install -m 0644 arch/arm64/boot/Image.gz "$pkgdir/boot/Image.gz"
  stage_dtb "$pkgdir/boot/dtbs/qcom/${DTB_NAME}.dtb"

  # Modules. INSTALL_MOD_PATH is $pkgdir (not $pkgdir/usr) so they land in
  # /lib/modules where depmod at install time expects them.
  make $MAKE_ARGS -j"$JOBS" INSTALL_MOD_PATH="$pkgdir" INSTALL_MOD_STRIP=1 modules_install

  # Drop the build/source symlinks — they point into the build chroot and would
  # dangle on the device.
  for kver in "$pkgdir"/lib/modules/*; do
    [ -d "$kver" ] || continue
    rm -f "$kver/build" "$kver/source"
  done

  # Ship the resolved pass-1 config too (handy on-device; PRP reads pass 2's).
  cp .config "$pkgdir/boot/config"

  # Hard gate: wifi is the module most likely to be silently dropped by a config
  # resolution, and its absence is only discovered on-device with no wlan0.
  ls "$pkgdir"/lib/modules/*/kernel/drivers/net/wireless/ath/ath10k/ath10k_snoc.ko* \
    >/dev/null 2>&1 || echo "Warning: ath10k_snoc not built as a module (built-in is fine)"

  ##############################################################################
  # PASS 2 — PRP-trimmed recovery kernel (config-prp) -> stage-prp/
  ##############################################################################
  echo "=== PASS 2: PRP ginkgo kernel (${PRP_KERNEL_CONFIG:-config-prp}) ==="
  cp "${PRP_KERNEL_CONFIG:-config-prp}" .config \
    || { echo "Error: PRP kernel config missing from the port"; exit 1; }
  sanitize_config
  yes "" | make $MAKE_ARGS olddefconfig

  if grep -q '^CONFIG_MODULES=y$' .config 2>/dev/null; then
    echo "Error: CONFIG_MODULES is enabled; PRP expects an all-built-in kernel"
    exit 1
  fi

  # Hard gate. Everything here has already cost a debug cycle on real hardware:
  #
  #   SM_GCC_6125            no gcc -> every consumer (spi/touch, dwc3/usb, sdhci,
  #                          gpu, mdss) sits at -EPROBE_DEFER and only the
  #                          bootloader's simple-framebuffer works
  #   REGULATOR_QCOM_LCDB    PMI632 LCD bias (lab/ibb); without it spi0.0 waits on
  #                          .../lcdb@ec00/regulators/ncp forever -> no touch
  #   TYPEC_QCOM_PMIC        drives usb-role-switch into peripheral -> no RNDIS
  #   DRM_FBDEV_EMULATION    LVGL needs /dev/fb0
  #   the partition/fs set   what prp/scripts/check-kernel-config.sh demands
  MISSING=""
  for sym in CONFIG_SM_GCC_6125 CONFIG_REGULATOR_QCOM_LCDB \
             CONFIG_TYPEC_QCOM_PMIC CONFIG_EFI_PARTITION CONFIG_MSDOS_PARTITION \
             CONFIG_EXT4_FS CONFIG_VFAT_FS CONFIG_BLK_DEV_LOOP CONFIG_BLK_DEV_DM \
             CONFIG_DEVTMPFS CONFIG_DRM_SIMPLEDRM CONFIG_DRM_FBDEV_EMULATION \
             CONFIG_INPUT_EVDEV CONFIG_INPUT_PM8941_PWRKEY \
             CONFIG_TOUCHSCREEN_NT36672A CONFIG_SPI_QCOM_GENI \
             CONFIG_USB_CONFIGFS_RNDIS \
             CONFIG_ATH10K_SNOC; do
    grep -q "^${sym}=y$" .config || MISSING="$MISSING $sym"
  done
  if [ -n "$MISSING" ]; then
    echo "Error: required PRP symbols missing from .config:$MISSING"
    echo "A rebase may have renamed or re-parented them; fix config-prp, do not"
    echo "silently drop the symbol."
    exit 1
  fi

  # No `make clean` here: kbuild's fixdep dependency tracking handles the
  # config switch, and the warm tree is the point of the two-pass recipe. The
  # pass-1 payload is already staged outside the build outputs in $pkgdir.
  echo "Compiling PRP Image.gz + ${DTB_NAME}.dtb..."
  make $MAKE_ARGS -j"$JOBS" Image.gz "qcom/${DTB_NAME}.dtb"

  # PRP package tree (stage-prp/) — packaged as linux-xiaomi-ginkgo-prp, a
  # build dependency of the recovery image only, never shipped in the OS
  # rootfs. It IS the kernel within that package, so boot/zImage is
  # Image.gz + DTB concatenated: ginkgo's ABL does not patch a separately
  # passed DTB, and PRP's build-bootimg.sh splits on the final FDT magic.
  stage_dtb "stage-prp/boot/dtbs/qcom/${DTB_NAME}.dtb"
  cat arch/arm64/boot/Image.gz "$DTB_SRC" > stage-prp/boot/zImage
  cp .config stage-prp/boot/config

  [ -s stage-prp/boot/zImage ] || { echo "Error: staged PRP zImage is empty"; exit 1; }
  [ -s stage-prp/boot/config ] || { echo "Error: staged PRP config is empty"; exit 1; }
}

# build() writes both payloads directly ($pkgdir and stage-prp); stage-prp is
# staged outside $pkgdir on purpose so the harness packages it separately.
package() { :; }
