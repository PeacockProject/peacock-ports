# shellcheck shell=sh
# go — build the Go toolchain from the upstream source tarball using the
# packaged go-bootstrap tree. The source tarball's top-level go/ directory is
# stripped by the default prepare(), so src/make.bash runs in the build dir.
# GOROOT_FINAL makes the installed toolchain report /usr/lib/go rather than
# the sandbox build path.

build() {
  unset GOROOT
  export GOROOT_BOOTSTRAP=/usr/lib/go-bootstrap
  export GOROOT_FINAL=/usr/lib/go
  export GOCACHE=/tmp/go-build-cache
  export GOPATH=/tmp/go-path
  export GOTOOLCHAIN=local
  export GOPROXY=off
  (
    cd src
    ./make.bash
  )
}

package() {
  cd "$srcdir"
  mkdir -p "$pkgdir/usr/lib/go" "$pkgdir/usr/bin"
  for d in api bin doc lib misc pkg src test; do
    [ -e "$d" ] && cp -a "$d" "$pkgdir/usr/lib/go/"
  done
  for f in VERSION LICENSE PATENTS README.md SECURITY.md go.env codereview.cfg; do
    [ -e "$f" ] && cp -a "$f" "$pkgdir/usr/lib/go/"
  done
  # Upstream ships intentionally unstripped ELF fixtures for the stdlib debug
  # tests. They are not part of the toolchain and would fail the ELF audit.
  rm -rf "$pkgdir/usr/lib/go/src/debug/elf/testdata" \
         "$pkgdir/usr/lib/go/src/debug/dwarf/testdata"
  ln -s ../lib/go/bin/go "$pkgdir/usr/bin/go"
  ln -s ../lib/go/bin/gofmt "$pkgdir/usr/bin/gofmt"
}
