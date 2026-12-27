# shellcheck shell=sh
# build_type = "kernel"
#
# arm64 (or $kernel_arch) kernel: a defconfig or in-port .config -> Image +
# dtb -> $pkgdir/boot/{zImage,config,dtbs/...} (+ modules). Optionally a second,
# PRP-trimmed kernel when a PRP config is set -> staged into stage-prp/, which
# the harness packages as the <name>-prp subpackage (a PRP build dep).
#
# The kernel is staged as a compressed boot/zImage, not a raw Image:
#   kernel_compress   "lz4" (default) or "gzip". LZ4 uses the legacy frame that
#                     MinKernel's qcom stage0 decodes several times faster than
#                     inflate. Bootloaders with a frozen gzip-only decompressor
#                     (MediaTek oppo-a16) must set "gzip".
#
# The port's ./build.sh sets:
#   kernel_defconfig   `make <defconfig>`     (or use kernel_config instead)
#   kernel_config      in-port .config file copied to .config
#                      (falls back to $KERNEL_CONFIG, exported by the harness
#                       from the manifest's kernel_config field)
#   kernel_dtb         dtb make target under arch/<arch>/boot/dts, no .dtb suffix
#                      e.g. "mediatek/oppo6765_20379" / "qcom/msm8953-xiaomi-daisy"
#   kernel_arch        default "arm64"
#   prp_kernel_config  in-port config for the recovery kernel (falls back to
#                      $PRP_KERNEL_CONFIG, exported from the manifest field)
# and MAY define these hooks (default no-ops), called after each config loads:
#   kernel_prepare_tree   one-time source/DTS fixups (before configuring)
#   kernel_configure      tweak .config for the full kernel
#   prp_configure         tweak .config for the PRP kernel
#
# Staging happens inside build() (not package()): the OS kernel must be staged
# BEFORE the PRP pass reconfigures the tree. The PRP pass is an incremental
# rebuild on the same warm tree — do NOT `make clean` between passes. That is
# the standard for every kernel port (see docs/adding-a-device.md).
# default_package() is a no-op; override package() in build.sh to add to the
# already-staged tree.
#
# NOTE: the single-kernel path is the proven one (oppo-a16). The dual path is
# covered by tests/buildlib_test.sh; daisy and ginkgo use their own raw
# build.sh for device-specific fixups, but follow the same two-pass order.

_karch() { printf '%s' "${kernel_arch:-arm64}"; }
_kmake() {
  set -- "ARCH=$(_karch)" "$@"
  [ -n "${CROSS_COMPILE:-}" ] && set -- "CROSS_COMPILE=$CROSS_COMPILE" "$@"
  make "$@"
}

# Compression for the staged boot/zImage. Resolved at call time so a port's
# build.sh (sourced before this lib) can set kernel_compress=gzip.
_kernel_compress() { printf '%s' "${kernel_compress:-lz4}"; }

# MinKernel's qcom stage0 loads the compressed kernel into a 32 MiB window.
# Enforced only on the LZ4 path, which exists to feed that loader.
KERNEL_MAX_LZ4_BYTES=33554432

# Strip baked-in compiler-capability symbols so they re-derive for the toolchain
# actually building here (an imported .config bakes in the original compiler's).
kernel_sanitize_config() {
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
    .config 2>/dev/null || true
}

_kernel_load_config() {  # $1: optional config file; else use $kernel_defconfig
  if [ -n "$1" ]; then
    cp "$1" .config
  else
    _kmake "${kernel_defconfig:?kernel: set kernel_defconfig or kernel_config in build.sh}"
  fi
  kernel_sanitize_config
  # vendor kernels frequently -Werror against modern toolchains
  [ -x ./scripts/config ] && ./scripts/config --disable WERROR 2>/dev/null || true
  yes "" | _kmake olddefconfig
}

# Stage the just-built kernel Image + dtb + config (+ modules) into a tree.
# $1 = destination tree (e.g. "$pkgdir" or "stage-prp"); $2 = "modules" to also
# modules_install (OS kernel only).
_kernel_stage() {
  _dest="$1"; arch="$(_karch)"
  mkdir -p "$_dest/boot/dtbs/$(dirname "$kernel_dtb")"
  _img="arch/$arch/boot/Image"
  _zimage="$_dest/boot/zImage"
  if [ -f "$_img" ]; then
    case "$(_kernel_compress)" in
      lz4)
        command -v lz4 >/dev/null 2>&1 ||
          peacock_die "kernel: lz4 not found (add lz4 to build_deps or set kernel_compress=gzip)"
        lz4 -l -9 -c "$_img" > "$_zimage"
        ;;
      gzip)
        # -n keeps the gzip header free of a timestamp (reproducible output).
        gzip -n -9 -c "$_img" > "$_zimage"
        ;;
      *)
        peacock_die "kernel: unknown kernel_compress '$(_kernel_compress)' (use lz4 or gzip)"
        ;;
    esac
  elif [ -f "arch/$arch/boot/Image.gz" ]; then
    # Defensive fallback for trees that only produce Image.gz. This keeps the
    # package buildable, but boot then pays the gzip decode cost.
    cp "arch/$arch/boot/Image.gz" "$_zimage"
  else
    peacock_die "kernel image not found"
  fi
  [ -s "$_zimage" ] || peacock_die "kernel: staged zImage is empty"
  if [ "$(_kernel_compress)" = lz4 ]; then
    _zsize=$(wc -c < "$_zimage")
    if [ "$_zsize" -gt "$KERNEL_MAX_LZ4_BYTES" ]; then
      peacock_die "kernel: staged zImage is $_zsize bytes, over MinKernel's 32 MiB kernel cap"
    fi
  fi
  dtb_out="arch/$arch/boot/dts/${kernel_dtb}.dtb"
  [ -s "$dtb_out" ] || peacock_die "DTB not built: $dtb_out"
  cp "$dtb_out" "$_dest/boot/dtbs/${kernel_dtb}.dtb"
  cp .config "$_dest/boot/config"
  if [ "${2:-}" = modules ] && grep -q '^CONFIG_MODULES=y' .config 2>/dev/null; then
    _kmake modules_install INSTALL_MOD_PATH="$_dest/usr"
  fi
}

kernel_prepare_tree() { :; }
kernel_configure() { :; }
prp_configure() { :; }

default_build() {
  : "${kernel_dtb:?kernel: set kernel_dtb in build.sh}"
  kernel_prepare_tree

  # --- full kernel -> $pkgdir (staged NOW, before any PRP clean) ---
  _kernel_load_config "${kernel_config:-${KERNEL_CONFIG:-}}"
  kernel_configure
  yes "" | _kmake olddefconfig
  _kmake -j"${jobs:-1}" Image "${kernel_dtb}.dtb"
  # Do not mask a modules failure: modules_install consumes modules.builtin,
  # which only a successful modules/modpost pass generates. A masked failure
  # here just resurfaces as a confusing _modinst_ error later.
  if grep -q '^CONFIG_MODULES=y' .config 2>/dev/null; then
    _kmake -j"${jobs:-1}" modules
  fi
  _kernel_stage "$pkgdir" modules
  peacock_msg "staged OS kernel -> $pkgdir/boot/zImage"

  # --- PRP-trimmed kernel -> stage-prp/ (the <name>-prp subpackage) ---
  prp_cfg="${prp_kernel_config:-${PRP_KERNEL_CONFIG:-}}"
  if [ -n "$prp_cfg" ]; then
    # No `make clean`: kbuild's fixdep tracking rebuilds only the objects the
    # PRP config invalidates, which is the point of the two-pass recipe.
    _kernel_load_config "$prp_cfg"
    prp_configure
    yes "" | _kmake olddefconfig
    _kmake -j"${jobs:-1}" Image "${kernel_dtb}.dtb"
    _kernel_stage stage-prp
    if [ "${prp_append_dtb:-no}" = yes ]; then
      cat "stage-prp/boot/dtbs/${kernel_dtb}.dtb" >> stage-prp/boot/zImage
    fi
    peacock_msg "staged PRP kernel -> stage-prp/boot/zImage"
  fi
}

# Staging is done in build() (must precede the PRP clean). Override package() in
# the port's build.sh to add to the already-staged $pkgdir tree.
default_package() { :; }

build() { default_build; }
package() { default_package; }
