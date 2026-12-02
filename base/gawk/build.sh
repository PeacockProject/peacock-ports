# shellcheck shell=sh
# gawk — provide the unqualified `awk` command expected by configure
# scripts and the rest of the build rootfs.

package() {
  default_install
  ln -sf gawk "$pkgdir/usr/bin/awk"
}
