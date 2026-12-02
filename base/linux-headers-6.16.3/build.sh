# shellcheck shell=sh
# linux-headers-6.16.3 — sanitized UAPI headers from the same tree as the
# daisy mainline kernel. Versioned on purpose: a downstream/vendor kernel may
# expose UAPI that mainline does not, and userland must be compiled against the
# header set that matches the kernel it runs on.

build() {
  case "${ARCH:-}" in
    arm64 | aarch64) karch=arm64 ;;
    arm | armv7 | armv7h) karch=arm ;;
    x86_64 | amd64) karch=x86 ;;
    "")
      karch="$(uname -m)"
      [ "$karch" = x86_64 ] && karch=x86
      ;;
    *) karch="$ARCH" ;;
  esac

  # INSTALL_HDR_PATH is the prefix: headers land in $pkgdir/usr/include.
  mkdir -p "$pkgdir/usr"
  make ARCH="$karch" INSTALL_HDR_PATH="$pkgdir/usr" headers_install
}

package() { :; }
