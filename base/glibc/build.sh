# shellcheck shell=sh
# glibc — native libc for PeacockOS. Built out of tree against the versioned
# UAPI package, with no distro patches. On x86_64 glibc's ABI installs the
# loader and shared libraries under /lib64; the rootfs usr-merge link maps
# /lib64 to /usr/lib. aarch64/armv7 use /lib. --libdir keeps the link-time
# objects (crt*.o, libc_nonshared.a, the libc.so linker script) in /usr/lib.

build() {
  _cross_args=""
  if [ -n "${CROSS_COMPILE:-}" ]; then
    # The full cross toolchain (cross-gcc-<arch>) carries the matching target
    # glibc sysroot, so glibc's own configure sees target headers and libs.
    # Point --with-headers at the target UAPI in that sysroot: the default is
    # the build root's /usr/include, which is the wrong architecture.
    _cross_headers="$("${CROSS_COMPILE}gcc" -print-sysroot)/usr/include"
    _cross_args="--host=${CROSS_COMPILE%-} --build=$(_peacock_build_triple) --with-headers=$_cross_headers"
    CC="${CROSS_COMPILE}gcc"
    CXX="${CROSS_COMPILE}g++"
    export CC CXX
  fi
  mkdir -p build-glibc
  (
    cd build-glibc
    # shellcheck disable=SC2086
    ../configure \
      --prefix=/usr \
      --libdir=/usr/lib \
      --enable-shared \
      --enable-stack-protector=strong \
      --disable-werror \
      $_cross_args
    make -j"${jobs:-1}"
  )
}

package() {
  make -C build-glibc DESTDIR="$pkgdir" install
  # locale-archive is part of the native runtime contract, not an optional
  # extra. localedef is built in build-glibc and writes into the stage.
  make -C build-glibc DESTDIR="$pkgdir" localedata/install-locales
}
