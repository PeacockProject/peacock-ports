# shellcheck shell=sh
# peacock-host — build the orchestration CLI from the vendored Peacock source
# tree with the repo's go toolchain. CGO is disabled, so the result is static
# and needs no C compiler. The module dependencies are vendored in the aux
# tarball, so the build is fully offline.

prepare() {
  tar -xzf peacock-src-0.1.0.tar.gz
}

build() {
  export CGO_ENABLED=0
  export GOFLAGS=-mod=vendor
  export GOPROXY=off
  export GOTOOLCHAIN=local
  export GOCACHE=/tmp/peacock-host-gocache
  export GOPATH=/tmp/peacock-host-gopath
  export HOME=/tmp
  go build -trimpath -buildvcs=false -ldflags "-s -w" -o peacock-host ./cmd/peacock
}

package() {
  mkdir -p "$pkgdir/usr/bin"
  cp peacock-host "$pkgdir/usr/bin/peacock-host"
  chmod 0755 "$pkgdir/usr/bin/peacock-host"
}
