#!/bin/sh
# phrog — the mobile greetd greeter shown before the Phosh session.
#
# Void has no phrog package. Build the Rust binary against the Peacock-built
# libphosh (phosh installs libphosh-0.45.pc, headers and GIR), then install the
# schemas, GNOME session definition, desktop entry, greetd config template and
# the greetd session wrapper.
#
# build.rs compiles the GResources and then copies the Phrog schema into
# $HOME/.local/share/glib-2.0/schemas and runs glib-compile-schemas, so HOME
# must point at a writable directory. xtask/dist-data is replaced with a sed
# substitution to avoid compiling the workspace helper.

build() {
	export HOME="$PWD/home"
	mkdir -p "$HOME"
	export CARGO_HOME="$PWD/cargo-home"
	cargo fetch --locked
	cargo build --release --locked --offline
}

package() {
	install -Dm644 data/mobi.phosh.phrog.gschema.xml \
		"$pkgdir/usr/share/glib-2.0/schemas/mobi.phosh.phrog.gschema.xml"
	install -Dm644 data/00_mobi.phosh.Phrog.gschema.override \
		"$pkgdir/usr/share/glib-2.0/schemas/00_mobi.phosh.Phrog.gschema.override"
	install -Dm644 data/phrog.session \
		"$pkgdir/usr/share/gnome-session/sessions/phrog.session"
	install -Dm644 data/mobi.phosh.Phrog.desktop \
		"$pkgdir/usr/share/applications/mobi.phosh.Phrog.desktop"
	install -Dm755 target/release/phrog "$pkgdir/usr/bin/phrog"
	install -Dm755 data/phrog-greetd-session \
		"$pkgdir/usr/libexec/phrog-greetd-session"

	install -d "$pkgdir/usr/share/phrog/autostart" "$pkgdir/etc/phrog/autostart"
	sed -e 's/@VT@/7/' -e 's/@USER@/greetd/' data/greetd-config.toml.in \
		> "$pkgdir/etc/phrog/greetd-config.toml"
}
