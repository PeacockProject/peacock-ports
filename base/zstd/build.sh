# shellcheck shell=sh
# zstd — upstream Makefile. Build the library plus the command-line tool; the
# library headers and shared object are what GCC's --with-zstd needs.

build() {
  make -j"${jobs:-1}" prefix=/usr
}

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
