# shellcheck shell=sh
# curl-prp — static-musl curl for the PRP recovery rootfs.
#
# Linked against the static OpenSSL built by openssl-prp (staged into the
# cross sysroot by build_dep_sysroot). --with-ca-bundle/--with-ca-path point
# at the ca-certificates package's paths, so https:// URLs are validated by
# default with no environment setup.

build() {
  case "${ARCH:-aarch64}" in
    arm64|aarch64)            ZIG_TARGET=aarch64-linux-musl ;;
    arm|armv7|armv7h|armhf)   ZIG_TARGET=arm-linux-musleabihf ;;
    x86_64|amd64)             ZIG_TARGET=x86_64-linux-musl ;;
    *)                        ZIG_TARGET="${ARCH}-linux-musl" ;;
  esac

  # build_dep_sysroot stages openssl-prp's payload at /usr/<triple>/usr.
  # Prefer the harness-provided triple, then fall back to a glob so a
  # toolchain-table rename does not silently link the host OpenSSL.
  _ossl=""
  if [ -n "${CROSS_COMPILE:-}" ]; then
    _triple="${CROSS_COMPILE%-}"
    if [ -f "/usr/${_triple}/usr/include/openssl/ssl.h" ]; then
      _ossl="/usr/${_triple}/usr"
    fi
  fi
  if [ -z "$_ossl" ]; then
    for _d in /usr/*-linux-*/usr; do
      if [ -f "${_d}/include/openssl/ssl.h" ]; then
        _ossl="$_d"
        break
      fi
    done
  fi
  [ -n "$_ossl" ] || peacock_die "openssl-prp sysroot not found (build_dep_sysroot staging missing)"

  # build_dep_sysroot stages openssl-prp into the harness's cross sysroot,
  # which also carries glibc headers. Those headers disagree with zig's musl
  # libc (notably strerror_r returns char* in glibc, int in musl), and
  # configure's feature probes then generate a curl that does not compile.
  # Copy just the OpenSSL headers/libs into a clean prefix and point the
  # build there, so zig's own musl headers are used.
  for _f in "$_ossl/include/openssl/ssl.h" "$_ossl/lib/libssl.a" "$_ossl/lib/libcrypto.a"; do
    [ -e "$_f" ] || peacock_die "openssl-prp payload missing $_f"
  done
  _ossl_stage=/tmp/curl-prp-ossl
  rm -rf "$_ossl_stage"
  mkdir -p "$_ossl_stage/include" "$_ossl_stage/lib"
  cp -R "$_ossl/include/openssl" "$_ossl_stage/include/"
  cp "$_ossl/lib/libssl.a" "$_ossl/lib/libcrypto.a" "$_ossl_stage/lib/"
  _ossl="$_ossl_stage"

  export HOME=/tmp
  export ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache
  export CC="zig cc -target ${ZIG_TARGET}"
  export AR="zig ar"
  export RANLIB="zig ranlib"
  export CFLAGS="-O2 -fno-omit-frame-pointer"
  export LDFLAGS="-static -s"
  # Do not let configure's optional pkg-config probes pick host libraries.
  export PKG_CONFIG=false

  echo "Configuring static-musl curl for ${ZIG_TARGET} against ${_ossl} (ARCH=${ARCH:-?})..."
  ./configure \
    --host="${ZIG_TARGET}" \
    --build="$(_peacock_build_triple)" \
    --prefix=/usr \
    --disable-shared --enable-static \
    --disable-ldap --disable-ldaps --disable-manual --disable-docs \
    --enable-ipv6 \
    --with-openssl="$_ossl" \
    --without-zlib --without-libpsl --without-brotli --without-zstd \
    --without-nghttp2 --without-ngtcp2 --without-nghttp3 \
    --without-libidn2 --without-libssh2 \
    --with-ca-bundle=/etc/ssl/certs/ca-certificates.crt \
    --with-ca-path=/etc/ssl/certs

  make -j"${jobs:-4}"
}

package() {
  install -d "$pkgdir/usr/bin"
  install -m 0755 src/curl "$pkgdir/usr/bin/curl"
}
