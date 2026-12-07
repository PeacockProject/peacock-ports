# shellcheck shell=sh
# lz4 — upstream Makefile. Installs the CLI, shared/static libraries, headers,
# pkg-config file and man pages under /usr.

build() {
  make -j"${jobs:-1}" PREFIX=/usr
}

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
