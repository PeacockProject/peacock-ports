#!/bin/sh
# phoc — the wlroots compositor Phosh runs on.
#
# Void has no phoc package. Like Alpine, build the bundled, Phoc-patched
# wlroots 0.20 statically (the patches add the text-input v3 protocol Phosh's
# on-screen keyboard needs). Use the system gmobile instead of the wrap.
#
# The tarball carries the patched wlroots source under subprojects/, but Meson
# only applies the wrap's diff_files when it downloads the wrap itself, so
# apply the same patches here before configuring.

prepare() {
	default_prepare

	for p in \
		text-input-v2/0001-text-input-v3-Introduce-version.patch \
		text-input-v2/0002-text-input-Add-version-2-events.patch \
		text-input-v2/0003-text-input-v3-Add-version-2-requests.patch \
		text-input-v2/0004-text-input-v3-Bump-protocol-version-to-2.patch \
		0001-Revert-layer-shell-error-on-0-dimension-without-anch.patch
	do
		patch -Np1 < "subprojects/packagefiles/wlroots/$p" \
			-d subprojects/wlroots-0.20.x
	done
}

build() {
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Db_lto=true \
		-Dembed-wlroots=enabled \
		-Dman=true \
		-Dtests=false \
		--default-library=static
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild -C output
	install -Dm755 tools/scale-to-fit "$pkgdir/usr/bin/scale-to-fit"

	# The embedded wlroots installs its development files; Phoc only ships
	# the compositor, so drop the duplicate headers, static archive and
	# pkg-config files.
	rm -rf "$pkgdir/usr/include" "$pkgdir/usr/lib/libwlroots-"*.a \
		"$pkgdir/usr/lib/pkgconfig"
}
