# shellcheck shell=sh
# openssl — ./Configure is openssl's own perl-driven configurator, not
# autotools, so this is a raw port. Configure with the final runtime paths
# (/usr, /etc/ssl) and install into $pkgdir via DESTDIR, so the stage tree is
# $pkgdir/usr/... + $pkgdir/etc/ssl/... and feather overlays it at /.
# (prepare() already extracted.)

build() {
  _cross_args=""
  if [ -n "${CROSS_COMPILE:-}" ]; then
    _host="${CROSS_COMPILE%-}"
    case "$_host" in
      aarch64*) _target=linux-aarch64 ;;
      arm*) _target=linux-armv4 ;;
      x86_64*) _target=linux-x86_64 ;;
      *) peacock_die "openssl: unsupported cross target $_host" ;;
    esac
    _cross_args="--cross-compile-prefix=$CROSS_COMPILE $_target"
  fi
  # shellcheck disable=SC2086
  ./Configure --prefix=/usr --openssldir=/etc/ssl --libdir=lib shared $_cross_args
  make -j"${jobs:-1}"
}

package() {
  make install_sw DESTDIR="$pkgdir"
}
