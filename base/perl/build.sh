# shellcheck shell=sh
# perl — ./Configure is perl's own configurator, not autotools, so this is a
# raw port. The base layer owns /usr, so configure with the /usr prefix and
# install into $pkgdir via DESTDIR; the stage tree is $pkgdir/usr/... and
# feather overlays it at /. (prepare() already extracted.)

build() {
  ./Configure -des -Dprefix="/usr"
  make -j"${jobs:-1}"
}

package() {
  make install DESTDIR="$pkgdir"
}
