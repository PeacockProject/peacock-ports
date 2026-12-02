# shellcheck shell=sh
# build_type = "cross"
#
# Shared driver for PeacockOS cross toolchains. A port's build.sh only sets:
#
#   cross_libc               "glibc" (freestanding kernel toolchain) or "musl"
#   cross_full               1 for a full glibc userspace toolchain
#   cross_triple             target GNU triple
#   cross_gcc_configure_args optional extra GCC configure flags (armv7)
#
# The port's [build].source is the binutils tarball, which the normal prepare
# phase extracts. GCC, and for musl/full glibc the target libc and kernel
# headers, are pinned here and fetched into the build directory. Everything
# installs straight into $pkgdir: /usr/bin/<triple>-*, /usr/lib/gcc/<triple>/,
# and for musl/full glibc a /usr/<triple>/ sysroot. There is no separate tools
# prefix.
#
# Freestanding glibc cross toolchains are for device kernels: a C compiler and
# libgcc, not a target libc. cross_full=1 adds a target glibc sysroot (kernel
# UAPI + glibc headers/libs) so the same compiler can build a complete glibc
# userspace package set. musl cross toolchains carry their own target libc
# because static recovery tools link against it.

CROSS_GCC_VERSION=15.2.0
CROSS_GCC_TARBALL="gcc-${CROSS_GCC_VERSION}.tar.xz"
CROSS_GCC_URL="https://ftpmirror.gnu.org/gnu/gcc/gcc-${CROSS_GCC_VERSION}/${CROSS_GCC_TARBALL}"
CROSS_GCC_SHA256="438fd996826b0c82485a29da03a72d71d6e3541a83ec702df4271f6fe025d24e"

CROSS_MUSL_VERSION=1.2.5
CROSS_MUSL_TARBALL="musl-${CROSS_MUSL_VERSION}.tar.gz"
CROSS_MUSL_URL="https://www.musl-libc.org/releases/${CROSS_MUSL_TARBALL}"
CROSS_MUSL_SHA256="a9a118bbe84d8764da0ea0d28b3ab3fae8477fc7e4085d90102b8596fc7c75e4"

CROSS_GLIBC_VERSION=2.42
CROSS_GLIBC_TARBALL="glibc-${CROSS_GLIBC_VERSION}.tar.xz"
CROSS_GLIBC_URL="https://ftpmirror.gnu.org/gnu/glibc/${CROSS_GLIBC_TARBALL}"
CROSS_GLIBC_SHA256="d1775e32e4628e64ef930f435b67bb63af7599acb6be2b335b9f19f16509f17f"

# Match the versioned UAPI package installed in the native rootfs. A full
# cross toolchain must expose the same kernel headers as the target runtime,
# otherwise userspace packages see a different UAPI than the device kernel.
CROSS_LINUX_VERSION=6.16.3
CROSS_LINUX_TARBALL="linux-${CROSS_LINUX_VERSION}-r0.tar.gz"
CROSS_LINUX_URL="https://github.com/msm8953-mainline/linux/archive/v${CROSS_LINUX_VERSION}-r0.tar.gz"
CROSS_LINUX_SHA256="f84c20e6dd6acf205fe1b64632a00d66307cc4676f5dc9b1d5ff7fe7867e2b1e"

_peacock_fetch_verified() {
  _url="$1"
  _dest="$2"
  _sha="$3"
  if [ ! -f "$_dest" ]; then
    _base="${_url##*/}"
    if [ -n "${PEACOCK_SOURCE_DIR:-}" ] && [ -f "$PEACOCK_SOURCE_DIR/$_base" ]; then
      peacock_msg "using $_base from $PEACOCK_SOURCE_DIR"
      cp -f "$PEACOCK_SOURCE_DIR/$_base" "$_dest"
    elif command -v curl >/dev/null 2>&1; then
      peacock_msg "downloading $_url"
      curl -fL --retry 3 -o "$_dest.part" "$_url"
      mv "$_dest.part" "$_dest"
    else
      peacock_die "cross: curl is required to fetch $_url"
    fi
  fi
  if [ -n "$_sha" ]; then
    _actual="$(sha256sum "$_dest" | awk '{print $1}')"
    [ "$_actual" = "$_sha" ] || peacock_die "cross: checksum mismatch for $_dest"
  else
    peacock_msg "warning: no checksum pinned for $_url"
  fi
}

_peacock_extract_to() {
  _archive="$1"
  _dest="$2"
  mkdir -p "$_dest"
  tar -xf "$_archive" -C "$_dest" --strip-components=1
}

_cross_host_arch() {
  case "${ARCH:-$(uname -m)}" in
    arm64 | aarch64) printf '%s' aarch64 ;;
    arm | armv7 | armv7h) printf '%s' armv7 ;;
    x86_64 | amd64) printf '%s' x86_64 ;;
    *) printf '%s' "${ARCH:-unknown}" ;;
  esac
}

_cross_target_arch() {
  case "$cross_triple" in
    aarch64*) printf '%s' aarch64 ;;
    arm-*) printf '%s' armv7 ;;
    x86_64*) printf '%s' x86_64 ;;
    *) printf '%s' unknown ;;
  esac
}

_cross_host_triple() {
  # The build machine, not ARCH: the harness sets ARCH to the target arch
  # even in a cross build. glibc uses --build to pick BUILD_CC; reporting
  # the target here makes it treat host-side build programs as target
  # programs and they stop running.
  case "$(uname -m)" in
    aarch64 | arm64) printf '%s' aarch64-linux-gnu ;;
    armv7l | armv7h | armhf) printf '%s' arm-linux-gnueabihf ;;
    x86_64 | amd64) printf '%s' x86_64-pc-linux-gnu ;;
    *) printf '%s' "$(uname -m)-linux-gnu" ;;
  esac
}

_cross_kernel_arch() {
  case "$(_cross_target_arch)" in
    aarch64) printf '%s' arm64 ;;
    armv7) printf '%s' arm ;;
    x86_64) printf '%s' x86 ;;
    *) printf '%s' "$(_cross_target_arch)" ;;
  esac
}

_cross_common_gcc_configure() {
  _gcc_src="$1"
  shift
  # Host-build (the one-time bootstrap publication) targets a seed tree that
  # is not mounted at /. Sandbox and rootfs builds leave PEACOCK_SYSROOT unset
  # and keep the normal /usr paths.
  _prefix="${PEACOCK_SYSROOT:-}"
  "$_gcc_src/configure" \
    --target="$cross_triple" \
    --prefix=/usr \
    --program-prefix="$cross_triple-" \
    --libdir=/usr/lib \
    --with-gmp="${_prefix}/usr" \
    --with-mpfr="${_prefix}/usr" \
    --with-mpc="${_prefix}/usr" \
    --with-isl="${_prefix}/usr" \
    --with-zstd="${_prefix}/usr" \
    --disable-multilib \
    --disable-bootstrap \
    --disable-nls \
    --disable-werror \
    ${cross_gcc_configure_args:-} \
    "$@"
}

_cross_build_binutils() {
  _sysroot_arg=""
  if [ "$cross_libc" = musl ] || [ "${cross_full:-0}" = 1 ]; then
    _sysroot_arg="--with-sysroot=/usr/$cross_triple"
  fi
  # Force the triple prefix even when target == host (x86_64 cross on an
  # x86_64 host). Without it, binutils installs plain as/ld and skips its
  # tooldir copies, while GCC installs a plain gcc; those names collide with
  # the native packages and leave GCC's /usr/<triple>/bin without an
  # assembler or linker.
  mkdir -p .cross/build/binutils
  (
    cd .cross/build/binutils
    "$_cross_root/configure" \
      --target="$cross_triple" \
      --prefix=/usr \
      --program-prefix="$cross_triple-" \
      --libdir=/usr/lib \
      --enable-ld=default \
      --disable-nls \
      --disable-werror \
      --disable-gprofng \
      --without-debuginfod \
      $_sysroot_arg
    # binutils' Makefile appends $(LEXLIB) to ar/ranlib/dlltool/windres.
    # Flex is only a source-generation tool here; letting configure record
    # -lfl leaves the cross tools dynamically tied to host libfl, which the
    # minimal PeacockOS rootfs deliberately does not carry.
    make -j"${jobs:-1}" LEXLIB=
    make install LEXLIB= DESTDIR="$pkgdir"
  )
}

_cross_build_gcc_freestanding() {
  mkdir -p .cross/build/gcc
  (
    cd .cross/build/gcc
    _cross_common_gcc_configure "$_cross_root/.cross/src/gcc" \
      --without-headers \
      --with-newlib \
      --enable-languages=c \
      --disable-shared \
      --disable-threads \
      --disable-libssp \
      --disable-libquadmath \
      --disable-libgomp \
      --disable-libatomic
    make -j"${jobs:-1}" all-gcc all-target-libgcc
    make install-gcc install-target-libgcc DESTDIR="$pkgdir"
  )
}

_cross_build_gcc_stage1() {
  mkdir -p .cross/build/gcc-stage1
  (
    cd .cross/build/gcc-stage1
    # Point the stage-1 compiler at the (still empty) target sysroot. It is
    # freestanding and never installed as a user-facing compiler, but without
    # a sysroot GCC's target search list ends in the host /usr/include. Host
    # headers then make libgcc's configure believe the target has sys/mman.h
    # and the gcov helpers fail on the missing target libc header.
    _cross_common_gcc_configure "$_cross_root/.cross/src/gcc" \
      --without-headers \
      --with-newlib \
      --with-sysroot="/usr/$cross_triple" \
      --enable-languages=c \
      --disable-shared \
      --disable-threads \
      --disable-libssp \
      --disable-libquadmath \
      --disable-libgomp \
      --disable-libatomic
    make -j"${jobs:-1}" all-gcc all-target-libgcc
    make install-gcc install-target-libgcc DESTDIR="$pkgdir"
  )
}

_cross_build_musl() {
  mkdir -p .cross/build/musl
  (
    cd .cross/build/musl
    CC="$cross_triple-gcc" "$_cross_root/.cross/src/musl/configure" \
      --target="$cross_triple" \
      --prefix=/usr
    make -j"${jobs:-1}"
    # Standard sysroot layout: /usr/<triple>/usr/{include,lib}.
    make install DESTDIR="$pkgdir/usr/$cross_triple"
    # musl's install links <syslibdir>/ld-musl-*.so.1 to the absolute target
    # path /usr/lib/libc.so. That path is outside the nested /usr/<triple>
    # sysroot, so point the loader link at the sysroot's own libc instead.
    for _ldso in "$pkgdir/usr/$cross_triple/lib"/ld-musl-*.so.1; do
      [ -L "$_ldso" ] && ln -sfn ../usr/lib/libc.so "$_ldso"
    done
  )
}

_cross_build_linux_headers() {
  _sysroot="$1"
  _peacock_fetch_verified "$CROSS_LINUX_URL" ".cross/src/$CROSS_LINUX_TARBALL" "$CROSS_LINUX_SHA256"
  _peacock_extract_to ".cross/src/$CROSS_LINUX_TARBALL" .cross/src/linux
  # The headers_install target copies the sanitized tree with rsync. The
  # minimal rootfs intentionally has no rsync, so generate the sanitized
  # headers in-tree and copy them into the sysroot ourselves.
  make -C .cross/src/linux -j"${jobs:-1}" \
    ARCH="$(_cross_kernel_arch)" \
    headers
  mkdir -p "$_sysroot/usr/include"
  cp -a .cross/src/linux/usr/include/. "$_sysroot/usr/include/"
}

_cross_build_glibc() {
  _sysroot="$1"
  _peacock_fetch_verified "$CROSS_GLIBC_URL" ".cross/src/$CROSS_GLIBC_TARBALL" "$CROSS_GLIBC_SHA256"
  _peacock_extract_to ".cross/src/$CROSS_GLIBC_TARBALL" .cross/src/glibc
  mkdir -p .cross/build/glibc
  (
    cd .cross/build/glibc
    # The stage-1 compiler was installed into $pkgdir with --prefix=/usr.
    # Its configured sysroot is /usr/<triple>; point the command-line sysroot
    # at the staged tree while glibc is being built, then install glibc into
    # that same staged sysroot.
    CC="$cross_triple-gcc --sysroot=$_sysroot" \
      CFLAGS="${CFLAGS:--O2}" \
      "$_cross_root/.cross/src/glibc/configure" \
      --host="$cross_triple" \
      --build="$(_cross_host_triple)" \
      --prefix=/usr \
      --libdir=/usr/lib \
      --with-headers="$_sysroot/usr/include" \
      --enable-shared \
      --enable-stack-protector=strong \
      --disable-werror
    # The bootstrap glibc is built before libstdc++ exists. glibc's
    # links-dso-program helper otherwise picks up the host g++ from PATH and
    # produces a host-arch object for a target link. CXX= selects the
    # support/links-dso-program-c variant, which needs only the target C
    # compiler and libgcc.
    make -j"${jobs:-1}" CXX=
    make install DESTDIR="$_sysroot"
  )
}

_cross_build_gcc_final() {
  # A musl sysroot has no kernel UAPI and recovery tools need C/C++ and
  # libgcc, not the runtime test/sanitizer libraries. libsanitizer in
  # particular would look for linux/*.h inside the musl sysroot.
  mkdir -p .cross/build/gcc-final
  (
    cd .cross/build/gcc-final
    _cross_common_gcc_configure "$_cross_root/.cross/src/gcc" \
      --enable-languages=c,c++ \
      --enable-shared \
      --enable-threads=posix \
      --enable-__cxa_atexit \
      --enable-clocale=gnu \
      --enable-default-pie \
      --enable-default-ssp \
      --with-sysroot="/usr/$cross_triple" \
      --with-build-sysroot="$pkgdir/usr/$cross_triple" \
      --disable-libsanitizer \
      --disable-libvtv \
      --disable-libitm \
      --disable-libquadmath \
      --disable-libgomp
    make -j"${jobs:-1}"
    make install DESTDIR="$pkgdir"
  )
}

cross_build() {
  : "${cross_libc:?cross: set cross_libc in build.sh}"
  : "${cross_triple:?cross: set cross_triple in build.sh}"
  case "$cross_libc" in
    glibc | musl) ;;
    *) peacock_die "cross: cross_libc must be glibc or musl, got $cross_libc" ;;
  esac

  _cross_root="$PWD"
  mkdir -p .cross/src .cross/build "$pkgdir"
  export PATH="$pkgdir/usr/bin:$PATH"

  # GCC 15.2's bundled libcody predates C++20 char8_t; a host g++ that
  # defaults to gnu++20/23 cannot compile its u8 literals. Pin the
  # host/build dialect to C++17. libcody's configure probe rejects any
  # explicit CXXFLAGS dialect newer than C++11, so relax it to "at least
  # C++11". Target C++ flags come from CXXFLAGS_FOR_TARGET, which keeps the
  # target compiler's default dialect.
  CXXFLAGS="${CXXFLAGS:--O2} -std=gnu++17"
  CXXFLAGS_FOR_TARGET="${CXXFLAGS_FOR_TARGET:--O2 -g}"
  export CXXFLAGS CXXFLAGS_FOR_TARGET

  _cross_build_binutils

  _peacock_fetch_verified "$CROSS_GCC_URL" ".cross/src/$CROSS_GCC_TARBALL" "$CROSS_GCC_SHA256"
  _peacock_extract_to ".cross/src/$CROSS_GCC_TARBALL" .cross/src/gcc
  sed -i 's/#if __cplusplus != 201103/#if __cplusplus < 201103/' .cross/src/gcc/libcody/configure

  if [ "$cross_libc" = musl ]; then
    _peacock_fetch_verified "$CROSS_MUSL_URL" ".cross/src/$CROSS_MUSL_TARBALL" "$CROSS_MUSL_SHA256"
    _peacock_extract_to ".cross/src/$CROSS_MUSL_TARBALL" .cross/src/musl
    _cross_build_gcc_stage1
    _cross_build_musl
    _cross_build_gcc_final
  elif [ "${cross_full:-0}" = 1 ]; then
    _sysroot="$pkgdir/usr/$cross_triple"
    mkdir -p "$_sysroot"
    _cross_build_linux_headers "$_sysroot"
    _cross_build_gcc_stage1
    _cross_build_glibc "$_sysroot"
    _cross_build_gcc_final
  else
    _cross_build_gcc_freestanding
  fi
}

cross_package() {
  # The package's ELF payload targets $cross_triple even when the artifact's
  # own arch is the build host. Tell peacock_tidy to use the target strip:
  # the host strip cannot parse a foreign-architecture ELF and would leave
  # the target sysroot libraries unstripped.
  CROSS_COMPILE="$cross_triple-"
  export CROSS_COMPILE

  if [ "$cross_libc" = musl ]; then
    # musl installs the sysroot as /usr/<triple>/usr/{include,lib} plus the
    # dynamic loader at /usr/<triple>/lib. Keep that standard layout; do not
    # replace the loader directory with a compatibility symlink.

    # The host-native musl-cross owns the unqualified musl-gcc/musl-g++
    # names. Other target packages install only the triple-prefixed tools, so
    # several musl-cross packages can coexist in one repo/rootfs.
    if [ "$(_cross_target_arch)" = "$(_cross_host_arch)" ]; then
      cat >"$pkgdir/usr/bin/musl-gcc" <<EOF
#!/bin/sh
exec $cross_triple-gcc "\$@"
EOF
      cat >"$pkgdir/usr/bin/musl-g++" <<EOF
#!/bin/sh
exec $cross_triple-g++ "\$@"
EOF
      chmod 0755 "$pkgdir/usr/bin/musl-gcc" "$pkgdir/usr/bin/musl-g++"
    fi
  fi
}

cross_check() {
  # No pipes: a missing tool must fail the check, not be masked by head.
  "$pkgdir/usr/bin/$cross_triple-gcc" --version
  "$pkgdir/usr/bin/$cross_triple-ld" --version

  if [ "${cross_full:-0}" = 1 ]; then
    # Link against the staged target sysroot. A freestanding compiler would
    # pass --version above but fail here on missing crt*.o/libc, which is
    # exactly the regression this check exists to catch.
    _sysroot="$pkgdir/usr/$cross_triple"
    printf 'int main(void) { return 0; }\n' >.cross/hello.c
    "$pkgdir/usr/bin/$cross_triple-gcc" \
      --sysroot="$_sysroot" \
      -o .cross/hello .cross/hello.c
    "$pkgdir/usr/bin/$cross_triple-readelf" -h .cross/hello >/dev/null
    "$pkgdir/usr/bin/$cross_triple-readelf" -l .cross/hello |
      grep -q 'Requesting program interpreter' ||
      peacock_die "cross: target hello is not dynamically linked against the target loader"
  fi
}

build() { cross_build; }
check() { cross_check; }
package() { cross_package; }
