# shellcheck shell=sh
# openssl-prp — static-musl OpenSSL for the PRP recovery rootfs.
#
# Two consumers:
#   * BusyBox wget's FEATURE_WGET_OPENSSL helper execs `openssl s_client`
#     for HTTPS, which performs real certificate verification (unlike
#     BusyBox's internal TLS).
#   * curl-prp links the static libssl/libcrypto built here.
#
# Everything is compiled with zig cc against musl, so the binaries need no
# glibc, dynamic loader, or shared libraries. The .a files and headers stay in
# the package for build_dep_sysroot consumers; PRP's rootfs assembly trims
# them from the runtime image.

build() {
  case "${ARCH:-aarch64}" in
    arm64|aarch64)            ZIG_TARGET=aarch64-linux-musl; OSSL_TARGET=linux-aarch64 ;;
    arm|armv7|armv7h|armhf)   ZIG_TARGET=arm-linux-musleabihf; OSSL_TARGET=linux-armv4 ;;
    x86_64|amd64)             ZIG_TARGET=x86_64-linux-musl; OSSL_TARGET=linux-x86_64 ;;
    *)                        ZIG_TARGET="${ARCH}-linux-musl"; OSSL_TARGET="linux-${ARCH}" ;;
  esac

  export HOME=/tmp
  export ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache
  export CC="zig cc -target ${ZIG_TARGET}"
  export AR="zig ar"
  export RANLIB="zig ranlib"
  export CFLAGS="-O2 -fno-omit-frame-pointer"
  export LDFLAGS="-static"

  echo "Configuring static-musl OpenSSL for ${ZIG_TARGET} (${OSSL_TARGET}, ARCH=${ARCH:-?})..."
  # OpenSSL's Configure prepends $CROSS_COMPILE to CC by default; the harness
  # exports the glibc cross prefix, but this build compiles with zig cc, so
  # clear it explicitly (otherwise the command becomes aarch64-linux-gnu-zig).
  ./Configure "${OSSL_TARGET}" \
    --cross-compile-prefix= \
    no-shared no-module no-tests no-docs \
    --prefix=/usr --openssldir=/etc/ssl --libdir=lib

  make -j"${jobs:-4}" build_sw
}

package() {
  make install_sw DESTDIR="$pkgdir"

  # c_rehash is a perl script; PRP has no perl and does not need it. The CA
  # bundle's OpenSSL default path (/etc/ssl/certs) is enough.
  rm -f "$pkgdir/usr/bin/c_rehash"

  # Keep only the runtime binary plus the link-time payload used by
  # curl-prp's build_dep_sysroot. The PRP rootfs assembly deletes *.a,
  # headers, and pkg-config files from the final recovery image.
}
