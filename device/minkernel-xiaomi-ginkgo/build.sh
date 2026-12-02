# shellcheck shell=sh
# minkernel-xiaomi-ginkgo — the bootloader type (lib/build/bootloader.sh) extracts,
# runs `make $make_args $make_target`, and installs $image under
# /usr/share/peacock/bootloaders/. This port only names the target + output.
#
# DEVICE and SOC are passed explicitly even though the Makefile defaults to the
# MediaTek target, so the port stays self-documenting / copy-pasteable.

make_target="bootimg-nokernel SOC=qcom DEVICE=ginkgo"
image="out/bootimg/mk-ginkgo-boot.img"
artifact="mk-ginkgo-boot.img"
