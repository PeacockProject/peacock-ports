#!/bin/sh
# phosh-mobile-settings — the mobile settings app.
#
# Void has no package. Build without the GNOME Control Center panels
# (`gcc-panels=false`): those pull the g-c-c source tree plus colord, krb5,
# samba, lm-sensors and friends, and are not needed for the Phosh-specific
# panels this app exists for.
#
# libcellbroadcast is fetched as a Meson subproject, so git is required.

build() {
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Db_lto=true \
		-Dgcc-panels=false \
		-Dgcc-po=false \
		-Dintrospection=false \
		-Dman=false \
		-Dexamples=false \
		-Dpolkit-group=wheel
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild --skip-subprojects -C output
}
