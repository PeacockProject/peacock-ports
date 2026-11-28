# shellcheck shell=sh
# feather (ftr) — the Peacock package manager + trust keyring. Built fully static
# against musl via zig cc so it runs on-device (PRP / installer) with no glibc.
# prepare() (default) extracts the upstream tarball (strip 1); build() cross-
# compiles ftr, ftr-agent, and peacock-install; package() installs all three
# under /usr/bin.

build() {
  # Map the kernel-style $ARCH the build injects to a zig musl target.
  case "${ARCH:-aarch64}" in
    arm64|aarch64)            ZIG_TARGET=aarch64-linux-musl ;;
    arm|armv7|armv7h|armhf)   ZIG_TARGET=arm-linux-musleabihf ;;
    x86_64|amd64)             ZIG_TARGET=x86_64-linux-musl ;;
    *)                        ZIG_TARGET="${ARCH}-linux-musl" ;;
  esac
  export ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache
  echo "Building feather (ftr) static for ${ZIG_TARGET} (ARCH=${ARCH:-?})..."
  make clean >/dev/null 2>&1 || true
  # -s strips symbols. Without it the three static binaries carry ~5 MiB of
  # debug info; stripped they total ~350 KiB on aarch64 musl.
  make build CC="zig cc -target ${ZIG_TARGET}" LDFLAGS="-static -s"
}

package() {
  mkdir -p "$pkgdir/usr/bin"
  install -m 0755 ftr "$pkgdir/usr/bin/ftr"
  # L1 broker, started by peacock-init before flavor entry.
  install -m 0755 ftr-agent "$pkgdir/usr/bin/ftr-agent"
  # Static L2 client; peacock-init copies it into the flavor at
  # /usr/local/bin/peacock-install.
  install -m 0755 peacock-install "$pkgdir/usr/bin/peacock-install"
}
