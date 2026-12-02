# shellcheck shell=sh
# zlib — upstream configure script (not autotools). Install the shared
# library and headers under /usr; zlib's SONAME layout is the normal one.

build() {
  if [ -n "${CROSS_COMPILE:-}" ]; then
    CC="${CROSS_COMPILE}gcc"
    AR="${CROSS_COMPILE}ar"
    RANLIB="${CROSS_COMPILE}ranlib"
    LDSHARED="${CROSS_COMPILE}gcc -shared"
    export CC AR RANLIB LDSHARED
  fi
  ./configure --prefix=/usr --shared
  make -j"${jobs:-1}"
}

package() {
  make install DESTDIR="$pkgdir"
}
