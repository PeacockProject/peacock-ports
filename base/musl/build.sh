# shellcheck shell=sh
# musl — host-native musl tree in a non-conflicting prefix. The cross
# toolchains are self-contained (they carry their own target sysroots); this
# package is the ordinary installable musl libc + headers and the generated
# GCC specs for manual native musl links.
#
# The unqualified musl-gcc/musl-g++ wrapper names belong to the musl-cross
# package whose target matches the repository architecture. Installing them
# here would collide with musl-cross-x86_64 in an x86_64 rootfs.

build() {
  ./configure \
    --prefix=/usr/lib/musl \
    --syslibdir=/usr/lib/musl/lib
  make -j"${jobs:-1}"
}

package() {
  make install DESTDIR="$pkgdir"

  incdir=/usr/lib/musl/include
  libdir=/usr/lib/musl/lib
  ldso="$libdir/$(basename "$(ls "$pkgdir$libdir"/ld-musl-*.so.1 | head -n1)")"

  # musl ships the spec generator; installing the generated specs keeps a
  # manual `gcc -specs ...` link from accidentally picking glibc start files.
  sh tools/musl-gcc.specs.sh "$incdir" "$libdir" "$ldso" \
    >"$pkgdir$libdir/musl-gcc.specs"
}
