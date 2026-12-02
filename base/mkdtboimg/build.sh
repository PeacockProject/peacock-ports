# shellcheck shell=sh
# mkdtboimg — AOSP's mkdtboimg.py, vendored in this port (Gitiles archives are
# generated on demand and not byte-stable). There is no source tarball.
prepare() { :; }

build() {
  python3 -m py_compile mkdtboimg.py
}

package() {
  install -Dm755 mkdtboimg.py "$pkgdir/usr/bin/mkdtboimg"
}
