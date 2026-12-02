# shellcheck shell=sh
# binutils — native target tools. Build out of tree so gcc/glibc can share the
# same source-download cache and so a rebuild never leaves objects in $srcdir.

build() {
  mkdir -p build-binutils
  (
    cd build-binutils
    ../configure \
      --prefix=/usr \
      --libdir=/usr/lib \
      --enable-shared \
      --enable-ld=default \
      --enable-plugins \
      --disable-nls \
      --disable-werror \
      --disable-gprofng \
      --without-debuginfod
    # ar/ranlib link $(LEXLIB) even though the tarball ships the generated
    # arlex.c with its own yywrap stub. On a host with flex that adds a
    # libfl.so.2 runtime dependency PeacockOS does not ship. A command-line
    # make variable propagates to every sub-make, unlike an environment
    # variable, which the top-level configure does not preserve.
    make -j"${jobs:-1}" LEXLIB=
  )
}

package() {
  make -C build-binutils DESTDIR="$pkgdir" install
}
