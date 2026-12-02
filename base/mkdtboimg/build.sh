# shellcheck shell=sh
# mkdtboimg — AOSP's mkdtboimg.py. The Gitiles archive is a flat directory
# (no top-level wrapper), unlike the release tarballs default_prepare expects.
strip=0

build() {
  python3 -m py_compile mkdtboimg.py
}

package() {
  install -Dm755 mkdtboimg.py "$pkgdir/usr/bin/mkdtboimg"
}
