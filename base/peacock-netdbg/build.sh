# shellcheck shell=sh
build() {
  ${CROSS_COMPILE:-}gcc -static -Os -s -o peacock-devssh devssh.c
}

package() {
  install -Dm755 peacock-netdbg.sh "$pkgdir/sbin/peacock-netdbg"
  install -Dm755 peacock-devssh "$pkgdir/sbin/peacock-devssh"
}
