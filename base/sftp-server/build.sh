# shellcheck shell=sh
# Only build the stdio subsystem. Dropbear handles transport and login.
build() {
  case "${ARCH:-arm64}" in
    arm64|aarch64) target=aarch64-linux-musl ;;
    arm|armv7|armv7h|armhf) target=arm-linux-musleabihf ;;
    x86_64|amd64) target=x86_64-linux-musl ;;
    *) target="${ARCH}-linux-musl" ;;
  esac
  export HOME=/tmp ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache
  export CC="zig cc -target $target" CFLAGS="-Os" LDFLAGS="-static"
  ./configure --host="$target" --without-openssl --without-zlib --without-pam --without-pie
  make -j"${jobs:-1}" sftp-server
}

package() {
  # SFTPSERVER_PATH in Dropbear's default_options.h.
  install -Dm755 sftp-server "$pkgdir/usr/libexec/sftp-server"
}
