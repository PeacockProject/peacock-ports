# shellcheck shell=sh
# build_type = "autotools"
#
# ./configure -> make -> make install DESTDIR=$pkgdir, decomposed so a port's
# ./build.sh can override ONE step and reuse the rest (last-definition-wins).
#
# Overridable entry points (call the matching default_* to reuse the impl):
#   configure()   default: ./configure --prefix=$prefix $configure_args
#   compile()     default: make -j$jobs $make_args
#   package()     default: make install DESTDIR=$pkgdir $make_install_args
#
# So a port that's standard-except-one-step writes just that step, e.g.:
#   configure() { ./autogen.sh; default_configure; }                  # pre-step
#   configure() { ./configure --prefix=/usr --enable-weird; }         # replace
#   package()   { default_install; ln -sf foo "$pkgdir/usr/bin/bar"; } # post-step
#
# Honors $prefix (default /usr), $configure_args, $make_args, $make_install_args.
# A non-empty CROSS_COMPILE (set by the harness for cross glibc/musl builds)
# adds --host/--build and points the tool variables at the target toolchain.

default_configure() {
  _cross_args=""
  if [ -n "${CROSS_COMPILE:-}" ]; then
    _cross_host="${CROSS_COMPILE%-}"
    _cross_args="--host=$_cross_host --build=$(_peacock_build_triple)"
    CC="${CC:-${CROSS_COMPILE}gcc}"
    CXX="${CXX:-${CROSS_COMPILE}g++}"
    AR="${AR:-${CROSS_COMPILE}ar}"
    RANLIB="${RANLIB:-${CROSS_COMPILE}ranlib}"
    STRIP="${STRIP:-${CROSS_COMPILE}strip}"
    NM="${NM:-${CROSS_COMPILE}nm}"
    LD="${LD:-${CROSS_COMPILE}ld}"
    OBJDUMP="${OBJDUMP:-${CROSS_COMPILE}objdump}"
    OBJCOPY="${OBJCOPY:-${CROSS_COMPILE}objcopy}"
    export CC CXX AR RANLIB STRIP NM LD OBJDUMP OBJCOPY

    # Target libraries staged for build_dep_sysroot live under the full
    # toolchain's /usr/<triple> sysroot. Restrict pkg-config to that tree and
    # prepend the sysroot to its paths, otherwise .pc files from the host
    # build root hand configure host -I/-L flags. Freestanding cross
    # toolchains have no such directory, so this stays a no-op for kernels.
    _cross_sysroot="/usr/$_cross_host"
    if [ -d "$_cross_sysroot" ]; then
      PKG_CONFIG_SYSROOT_DIR="$_cross_sysroot"
      PKG_CONFIG_LIBDIR="$_cross_sysroot/usr/lib/pkgconfig:$_cross_sysroot/usr/share/pkgconfig:$_cross_sysroot/usr/lib64/pkgconfig"
      PKG_CONFIG_PATH=""
      export PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
    fi
  fi
  # shellcheck disable=SC2086
  ./configure --prefix="${prefix:-/usr}" $_cross_args ${configure_args:-}
}
default_compile() {
  # shellcheck disable=SC2086
  make -j"${jobs:-1}" ${make_args:-}
}
default_install() {
  # shellcheck disable=SC2086
  make install DESTDIR="$pkgdir" ${make_install_args:-}
}

configure() { default_configure; }
compile() { default_compile; }
build() { configure; compile; }
package() { default_install; }
