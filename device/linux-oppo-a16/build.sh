# shellcheck shell=sh
# linux-oppo-a16 — single MTK 4.19 vendor kernel.
#
# All build logic lives in the kernel build type (lib/build/kernel.sh):
# defconfig -> sanitize -> Image -> gzip boot/zImage + dtb -> stage. This port
# only supplies the device knobs below. (Define kernel_configure()/
# kernel_prepare_tree() here if this device ever needs config/DTS tweaks.)
#
# MediaTek's frozen stage0 (minkernel-oppo-a16) only inflates gzip kernels, so
# opt out of the build type's LZ4 default.
#
# The project-specific oppo6765_20379 DTS cannot be built from this source
# drop: every oppo6765_* variant includes a per-project cust.dtsi that OPPO
# ships outside the kernel tree. The previously booting PRP kernel used the
# generic MT6765G DTB (the bootloader supplies the device DTB; PRP does not
# embed one), so stage that buildable target.
#
# UNVERIFIED MTK 4.19 vendor build — may need iteration:
#   * defconfig: $OPPO_A16_DEFCONFIG overrides (tree also ships
#     oppo6765_20375_defconfig / oppo6765_21281_defconfig).
#   * toolchain: build.config.mtk.aarch64.gcc exists, so cross-GCC should work.

kernel_defconfig="${OPPO_A16_DEFCONFIG:-oppo6765_defconfig}"
kernel_dtb="mediatek/mt6765"
kernel_compress="gzip"
