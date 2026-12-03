# shellcheck shell=sh
# minkernel-xiaomi-daisy — the bootloader type (lib/build/bootloader.sh)
# extracts, runs `make $make_args $make_target`, and installs $image under
# /usr/share/peacock/bootloaders/. This port only names the target + output.
#
# SOC is passed explicitly: the qcom stage0 tree is shared with ginkgo
# (SM6125), so the device alone does not select the SoC family.

make_target="bootimg-nokernel SOC=qcom DEVICE=daisy"
image="out/bootimg/mk-daisy-boot.img"
artifact="mk-daisy-boot.img"
