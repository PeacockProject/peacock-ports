# shellcheck shell=sh
# feather (ftr) — the Peacock package manager + trust keyring. Built fully static
# against musl with the PeacockOS musl cross compiler so it runs on-device
# (PRP / installer) with no glibc. prepare() (default) extracts the upstream
# tarball (strip 1); build() cross-compiles ftr, ftr-agent, and peacock-install;
# package() installs all three under /usr/bin.

build() {
  # libc = "musl" makes Peacock resolve musl-cross-<arch> and export the
  # matching CROSS_COMPILE prefix (for example x86_64-linux-musl-).
  cc="${CROSS_COMPILE:-}gcc"
  command -v "$cc" >/dev/null 2>&1 || {
    echo "feather: musl cross compiler not found: $cc" >&2
    exit 1
  }
  echo "Building feather (ftr) static with $cc (ARCH=${ARCH:-?})..."
  make clean >/dev/null 2>&1 || true
  # -s strips symbols. Without it the three static binaries carry ~5 MiB of
  # debug info; stripped they total ~350 KiB on aarch64 musl.
  make build CC="$cc" LDFLAGS="-static -s"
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
