# shellcheck shell=sh
# zig — unpack the official self-contained host toolchain. The tarball has a
# top-level zig-x86_64-linux-0.15.2/ directory, so prepare() extracts it
# verbatim instead of using the default --strip-components=1.

prepare() {
  tar -xJf zig-x86_64-linux-0.15.2.tar.xz
}

package() {
  mkdir -p "$pkgdir/usr/lib" "$pkgdir/usr/bin"
  cp -a zig-x86_64-linux-0.15.2 "$pkgdir/usr/lib/zig"
  ln -s ../lib/zig/zig "$pkgdir/usr/bin/zig"
}
