#!/bin/sh
# feedbackd — libfeedback plus the feedback daemon used by Phosh.
#
# Void has no feedbackd package. Build the daemon and the shared library with
# introspection/VAPI (phosh links libfeedback; the GIR is useful for plugins),
# but skip tests and documentation. The systemd unit and sysusers files are
# installed for compatibility; Void's runit ignores them and the daemon is
# started by the Phosh session/DBus activation.

build() {
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Ddaemon=true \
		-Dudev=true \
		-Dmedia-roles=true \
		-Dintrospection=enabled \
		-Dvapi=true \
		-Dgtk_doc=false \
		-Dman=false \
		-Dtests=false
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild -C output

	# Void's libudev.pc advertises libdir=/usr/lib64, and /usr/lib64 is a
	# base-files symlink to /usr/lib in the real root. When installing into
	# DESTDIR that symlink does not exist yet, so Meson creates a real
	# /usr/lib64 tree. Move the rules to the canonical location instead of
	# shipping a directory that shadows the symlink.
	if [ -d "$pkgdir/usr/lib64/udev" ]; then
		mkdir -p "$pkgdir/usr/lib"
		mv "$pkgdir/usr/lib64/udev" "$pkgdir/usr/lib/udev"
		rmdir "$pkgdir/usr/lib64"
	fi
}
