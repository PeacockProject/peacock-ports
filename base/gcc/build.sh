# shellcheck shell=sh
# gcc — native C/C++ toolchain. The arithmetic prerequisites are normal
# PeacockOS packages installed under /usr; GCC's in-tree download script is
# never used. --disable-bootstrap keeps package builds reproducible: the
# stage-1 compiler is the already-installed compiler, not a one-off host mix.

build() {
  # The compiler installed for this rebuild may still carry its target
  # runtime libraries in /usr/lib64. The minimal rootfs has no /usr/lib64,
  # so make them visible to the dynamic loader before invoking g++.
  if [ -d /usr/lib64 ] && [ ! -L /usr/lib64 ]; then
    mkdir -p /usr/lib
    cp -a /usr/lib64/. /usr/lib/
    rm -rf /usr/lib64
    ln -s lib /usr/lib64
  fi

  # GCC 15.2's bundled libcody predates C++20 char8_t: it passes u8"..."
  # literals to a `char const (&)[N]` template. A host g++ that defaults to
  # gnu++20/23 (e.g. GCC 16) rejects that, so pin the host/build dialect to
  # C++17. libcody's configure probe rejects any explicit CXXFLAGS dialect
  # newer than C++11, even though its code is fine through C++17; relax that
  # probe to "at least C++11". Target libraries keep the target compiler's
  # default dialect.
  CXXFLAGS="${CXXFLAGS:--O2} -std=gnu++17"
  CXXFLAGS_FOR_TARGET="${CXXFLAGS_FOR_TARGET:--O2 -g}"
  export CXXFLAGS CXXFLAGS_FOR_TARGET
  sed -i 's/#if __cplusplus != 201103/#if __cplusplus < 201103/' libcody/configure

  # Host-build has no /usr-rooted seed: the target is a tree elsewhere, so
  # point GCC's arithmetic prerequisites and its build-time target headers at
  # that tree explicitly. --with-build-sysroot (not --with-sysroot) keeps the
  # installed compiler free of a bootstrap-host path. A sandbox or rootfs
  # build leaves PEACOCK_SYSROOT unset and keeps plain /usr paths.
  tool_prefix="${PEACOCK_SYSROOT:-}"
  build_sysroot=""
  if [ -n "$tool_prefix" ]; then
    build_sysroot="--with-build-sysroot=$tool_prefix"
  fi
  mkdir -p build-gcc
  (
    cd build-gcc
    ../configure \
      --prefix=/usr \
      --libdir=/usr/lib \
      --enable-languages=c,c++ \
      --enable-shared \
      --enable-threads=posix \
      --enable-__cxa_atexit \
      --enable-clocale=gnu \
      --enable-default-pie \
      --enable-default-ssp \
      --enable-linker-build-id \
      --enable-lto \
      --enable-plugin \
      --with-linker-hash-style=gnu \
      --with-gmp="${tool_prefix}/usr" \
      --with-mpfr="${tool_prefix}/usr" \
      --with-mpc="${tool_prefix}/usr" \
      --with-isl="${tool_prefix}/usr" \
      --with-zstd="${tool_prefix}/usr" \
      $build_sysroot \
      --disable-multilib \
      --disable-bootstrap \
      --disable-nls \
      --disable-werror
    make -j"${jobs:-1}"
  )
}

package() {
  make -C build-gcc DESTDIR="$pkgdir" install
  ln -sf gcc "$pkgdir/usr/bin/cc"
  ln -sf g++ "$pkgdir/usr/bin/c++"
  # GCC installs the target runtime libraries under /usr/lib64 on x86_64.
  # PeacockOS keeps runtime libraries in /usr/lib and has no /usr/lib64 in
  # the minimal rootfs, so install them there and leave the conventional
  # /usr/lib64 -> lib symlink for GCC's own search path.
  if [ -d "$pkgdir/usr/lib64" ]; then
    mkdir -p "$pkgdir/usr/lib"
    cp -a "$pkgdir/usr/lib64/." "$pkgdir/usr/lib/"
    rm -rf "$pkgdir/usr/lib64"
    ln -s lib "$pkgdir/usr/lib64"
  fi
}
