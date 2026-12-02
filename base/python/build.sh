# shellcheck shell=sh
# python — CPython built against the seed/rootfs libraries, not host
# libraries. Host-build exports PEACOCK_SYSROOT when the target tree is not
# at /; sandbox and rootfs builds leave it unset and use /usr.

build() {
  sysroot="${PEACOCK_SYSROOT:-}"
  ./configure \
    --prefix=/usr \
    --enable-shared \
    --with-openssl="$sysroot/usr" \
    --with-system-expat \
    --with-system-ffi \
    --with-readline=readline \
    --with-ensurepip=install \
    --disable-test-modules
  make -j"${jobs:-1}"
}

package() {
  # ensurepip runs the freshly built interpreter; keep the build tree's
  # libpython on its loader path until make install has copied the library.
  #
  # The build-dep python may already carry pip in the overlay's
  # /usr/lib/python3.14/site-packages. ensurepip then reports "Requirement
  # already satisfied" and installs nothing, silently dropping pip from the
  # new package. Hide any overlay pip for the duration of make install so
  # --with-ensurepip=install puts a pip into this package.
  stashed=
  for p in /usr/lib/python3.14/site-packages/pip /usr/lib/python3.14/site-packages/pip-*.dist-info; do
    [ -e "$p" ] || continue
    mv "$p" "$p.peacock-hidden"
    stashed="$stashed $p"
  done
  LD_LIBRARY_PATH="$PWD:${LD_LIBRARY_PATH:-}" make install DESTDIR="$pkgdir"
  for p in $stashed; do
    mv "$p.peacock-hidden" "$p"
  done
  [ -x "$pkgdir/usr/bin/pip3" ] || peacock_die "python: ensurepip did not install pip"
}
