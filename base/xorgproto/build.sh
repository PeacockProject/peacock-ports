# shellcheck shell=sh
# xorgproto — headers and pkg-config metadata only.

build() {
  meson setup build --prefix=/usr --libdir=/usr/lib -Dlegacy=false
  meson compile -C build -j "${jobs:-1}"
}

package() {
  DESTDIR="$pkgdir" meson install -C build
}
