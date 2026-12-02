# shellcheck shell=sh
# dtc — upstream Makefile. Disable optional libyaml support so the package
# does not pull a YAML library into the base build closure.

build() {
  make -j"${jobs:-1}" PREFIX=/usr NO_YAML=1
}

package() {
  make install DESTDIR="$pkgdir" PREFIX=/usr
}
