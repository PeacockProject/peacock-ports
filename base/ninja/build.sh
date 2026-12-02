# shellcheck shell=sh
# ninja — the upstream bootstrap path needs only Python and a C++ compiler.

build() {
  python3 configure.py --bootstrap
}

package() {
  install -Dm755 ninja "$pkgdir/usr/bin/ninja"
}
