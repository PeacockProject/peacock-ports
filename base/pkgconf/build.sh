# shellcheck shell=sh
# pkgconf — configure scripts and .pc consumers call the historical
# `pkg-config` name; the implementation is pkgconf.

package() {
  default_install
  ln -sf pkgconf "$pkgdir/usr/bin/pkg-config"
}
