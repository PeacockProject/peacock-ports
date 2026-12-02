# shellcheck shell=sh
# pixman — meson/ninja. Tests, demos, GTK, and libpng are not part of the
# runtime package, so keep the build closure minimal.

build() {
  meson setup build \
    --prefix=/usr \
    --libdir=/usr/lib \
    --buildtype=release \
    -Dtests=disabled \
    -Ddemos=disabled \
    -Dgtk=disabled \
    -Dlibpng=disabled
  meson compile -C build -j "${jobs:-1}"
}

package() {
  DESTDIR="$pkgdir" meson install -C build
}
