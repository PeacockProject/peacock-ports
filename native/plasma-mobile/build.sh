#!/bin/sh
# plasma-mobile — the Plasma shell for phones and tablets.
#
# Void has no plasma-mobile package, but ships Plasma 6.8.4, KF6 6.32, Qt
# 6.11 and all the required KF6/Plasma development files, so this is a plain
# CMake build. The systemd unit is not installed because Void uses runit; the
# wayland-sessions desktop file starts the session directly.

prepare() {
	default_prepare

	# Void's aarch64 KPipeWire/ModemManagerQt packages were cross-built and
	# their CMake targets point at /usr/aarch64-linux-gnu/usr/include.
	# Rewrite those paths in the build root so the imported targets resolve.
	for d in /usr/lib/cmake /usr/lib64/cmake; do
		[ -d "$d" ] || continue
		grep -rl '/usr/aarch64-linux-gnu/usr/include' "$d" 2>/dev/null |
			while read -r f; do
				sed -i 's#/usr/aarch64-linux-gnu/usr/include#/usr/include#g' "$f"
			done
	done
}

build() {
	cmake -S . -B output \
		-DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_INSTALL_PREFIX=/usr \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DBUILD_TESTING=OFF \
		-DINSTALL_SYSTEMD_SERVICE=OFF
	cmake --build output -j "${JOBS:-4}"
}

package() {
	DESTDIR="$pkgdir" cmake --install output
}
