# shellcheck shell=sh
# go-bootstrap — unpack the official Go distribution under
# /usr/lib/go-bootstrap. It is never linked into /usr/bin; the source-built
# `go` package uses it only as GOROOT_BOOTSTRAP. The tarball has a top-level
# go/ directory, so prepare() extracts verbatim instead of using the default
# --strip-components=1.

prepare() {
  tar -xzf go1.26.5.linux-amd64.tar.gz
}

package() {
  mkdir -p "$pkgdir/usr/lib"
  cp -a go "$pkgdir/usr/lib/go-bootstrap"
  # The Go source tree carries intentionally unstripped ELF fixtures under
  # src/debug/*/testdata. They are only inputs to the stdlib's own debug tests,
  # not part of the toolchain, and would fail the package ELF audit.
  rm -rf "$pkgdir/usr/lib/go-bootstrap/src/debug/elf/testdata" \
         "$pkgdir/usr/lib/go-bootstrap/src/debug/dwarf/testdata"
}
