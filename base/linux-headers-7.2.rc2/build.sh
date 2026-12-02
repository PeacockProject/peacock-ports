# shellcheck shell=sh
# linux-headers-7.2.rc2 — sanitized UAPI headers from the ginkgo mainline
# tree. Kept as an explicit version so a future kernel bump cannot silently
# change the UAPI a pinned device build compiles against.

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

  mkdir -p "$pkgdir/usr"
  make ARCH="$karch" INSTALL_HDR_PATH="$pkgdir/usr" headers_install
}

package() { :; }
