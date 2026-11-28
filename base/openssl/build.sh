# shellcheck shell=sh
# openssl — ./Configure is openssl's own perl-driven configurator, not
# autotools, so this is a raw port. Configure with the final runtime paths
# (/usr, /etc/ssl) and install into $pkgdir via DESTDIR, so the stage tree is
# $pkgdir/usr/... + $pkgdir/etc/ssl/... and feather overlays it at /.
# (prepare() already extracted.)

build() {
  ./Configure --prefix=/usr --openssldir=/etc/ssl --libdir=lib shared
  make -j"${jobs:-1}"
}

package() {
  make install_sw DESTDIR="$pkgdir"
}
