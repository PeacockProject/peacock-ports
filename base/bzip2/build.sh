# shellcheck shell=sh
# bzip2 1.0.8 has a hand-written Makefile: its `all` target runs the upstream
# self-test (needs cmp + the sample files) and `install` ignores DESTDIR.
# Build only the artifacts and stage them explicitly.

compile() {
  make -j"${jobs:-1}" libbz2.a bzip2 bzip2recover
}

package() {
  install -d "$pkgdir/usr/bin" "$pkgdir/usr/lib" "$pkgdir/usr/include"
  install -m 0755 bzip2 "$pkgdir/usr/bin/bzip2"
  ln -sf bzip2 "$pkgdir/usr/bin/bunzip2"
  ln -sf bzip2 "$pkgdir/usr/bin/bzcat"
  install -m 0755 bzip2recover "$pkgdir/usr/bin/bzip2recover"
  install -m 0644 libbz2.a "$pkgdir/usr/lib/libbz2.a"
  install -m 0644 bzlib.h "$pkgdir/usr/include/bzlib.h"
}
