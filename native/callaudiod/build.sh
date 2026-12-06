#!/bin/sh
# callaudiod — call audio routing daemon; also installs libcallaudio, its
# headers and pkg-config file (phosh links libcallaudio for the call UI).
#
# Void has no callaudiod package. Alpine splits the CLI into callaudiocli and
# the library into callaudiod-libs; Peacock ships one package so phosh can
# build against the headers without a separate -dev package.

build() {
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Db_lto=true
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild -C output
}
