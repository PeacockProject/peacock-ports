# shellcheck shell=sh
# cmake — bootstrap the upstream build system. The bundled libraries keep
# the build closure small and avoid pulling CMake's optional GUI/network
# dependencies into the base toolchain.

build() {
  ./bootstrap \
    --prefix=/usr \
    --parallel="${jobs:-1}" \
    --no-qt-gui \
    --no-system-libs \
    -- -DBUILD_CursesDialog=OFF -DCMAKE_BUILD_TYPE=Release
  make -j"${jobs:-1}"
}

package() {
  make install DESTDIR="$pkgdir"
}
