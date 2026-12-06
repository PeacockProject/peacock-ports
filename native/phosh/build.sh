#!/bin/sh
# phosh — the mobile GNOME shell, plus libphosh and its headers/pkg-config.
#
# Void has no phosh package. The build needs the Peacock-built gmobile,
# feedbackd and callaudiod (libcallaudio). libcall-ui and gvc are fetched as
# Meson subprojects, so git is a build dependency.
#
# `bindings-lib=true` installs libphosh-0.45 headers and libphosh.pc; phrog
# and phosh-mobile-settings need them. Tests are disabled (Phoc's tests need a
# live compositor) and the man pages are skipped.

prepare() {
	# GNOME 48 keeps the brightness keybindings in
	# org.gnome.settings-daemon.plugins.media-keys; GNOME 49 moved them to
	# org.gnome.shell.keybindings. Phosh 0.59 assumes the latter and aborts in
	# g_settings_get_strv() when the key is absent, which kills the whole
	# session. Skip keys the running schema does not provide so one schema
	# drift cannot take the shell down.
	patches="patches/phosh-0.59-keybinding-compat.patch"
	default_prepare

	# Void ships dconf 0.40.0. Phosh only uses dconf_client_new/read/
	# write_fast/sync, which are all present in 0.40, so relax upstream's
	# conservative >= 0.49 floor instead of shipping a second dconf.
	sed -i "s/dependency('dconf', version: '>= 0.49')/dependency('dconf', version: '>= 0.40.0')/" meson.build
	# Void ships qrcodegen headers and a static library but no pkg-config
	# file, while phosh's Wi-Fi hotspot plugin asks for dependency
	# ('qrcodegen'). Generate the missing metadata locally.
	mkdir -p qrcodegen-pc
	cat > qrcodegen-pc/qrcodegen.pc <<'EOF'
prefix=/usr
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include

Name: qrcodegen
Description: QR Code generator library
Version: 1.8.0
Libs: -L${libdir} -lqrcodegen
Cflags: -I${prefix}/include/qrcodegen
EOF
}

build() {
	export PKG_CONFIG_PATH="$PWD/qrcodegen-pc:${PKG_CONFIG_PATH:-}"
	meson setup output \
		--prefix=/usr \
		--libdir=lib \
		--buildtype=release \
		-Db_lto=true \
		-Dtests=false \
		-Dphoc_tests=disabled \
		-Dman=false \
		-Dbindings-lib=true
	meson compile -C output
}

package() {
	DESTDIR="$pkgdir" meson install --no-rebuild --skip-subprojects -C output
}
