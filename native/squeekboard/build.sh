#!/bin/sh
# squeekboard — the Phosh on-screen keyboard.
#
# Void has no squeekboard package. Upstream 1.43.1 predates Rust 1.98's
# invalid_runtime_symbol_definitions lint, so carry the close() signature
# fix. Void uses runit, so the systemd user unit from Alpine's patch set is
# not needed: phosh.session lists sm.puri.OSK0 in RequiredComponents and
# gnome-session starts it, which the compatibility desktop link provides.

build() {
	meson setup output \
		--buildtype=release \
		--prefix=/usr \
		-Dtests=false \
		-Dstrict=false
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install -C output --no-rebuild

	# phosh.session's RequiredComponents asks for sm.puri.OSK0, while
	# upstream installs only sm.puri.Squeekboard.desktop. Provide the
	# session-visible name as a link to the real entry (as Debian does).
	ln -sf sm.puri.Squeekboard.desktop \
		"$pkgdir/usr/share/applications/sm.puri.OSK0.desktop"
}
