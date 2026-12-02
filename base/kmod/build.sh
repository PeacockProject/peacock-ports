# shellcheck shell=sh
# kmod builds one multicall binary; upstream marks the per-tool symlinks as
# noinst_SCRIPTS, so `make install` does not create them. Distros install the
# links themselves; kernel modules_install needs depmod on PATH.
package() {
  default_install
  for tool in depmod insmod lsmod modinfo modprobe rmmod; do
    ln -sf kmod "$pkgdir/usr/bin/$tool"
  done
}
