#!/bin/sh
# gmobile — GLib helpers shared by the Phosh stack.
#
# Void has no gmobile package, so Peacock builds it as a native package for
# the Void flavor. Phosh, feedbackd, phoc and phosh-mobile-settings all link
# against it.
#
# Build options match Alpine's APKBUILD: introspection and VAPI on (Phosh's
# Vala/JS-facing bits use the GIR), examples/tests/docs off to keep the
# package small.

build() {
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Dexamples=false \
		-Dtests=false \
		-Dgtk_doc=false \
		-Dman=false \
		-Dintrospection=true \
		-Dvapi=true \
		-Dhwdb=true
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild -C output
}
