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
	# CMake 4.2 fails Qt6Config's component lookup when Qt restricts
	# find_package to PATHS <qt-cmake-dir> NO_DEFAULT_PATH: it then only
	# checks flat Qt6QuickConfig.cmake paths and misses the Qt6Quick/
	# subdirectory. Let Qt's component lookup use the default search paths
	# as well, where the subdirectory is found.
	cmake -S . -B output \
		-DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_INSTALL_PREFIX=/usr \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DKDE_INSTALL_QMLDIR=lib/qt6/qml \
		-DKDE_INSTALL_QTPLUGINDIR=lib/qt6/plugins \
		-DKDE_INSTALL_PLUGINDIR=lib/qt6/plugins \
		-DQT_DISABLE_NO_DEFAULT_PATH_IN_QT_PACKAGES=ON \
		-DBUILD_TESTING=OFF \
		-DINSTALL_SYSTEMD_SERVICE=OFF
	cmake --build output -j "${JOBS:-4}"
}

package() {
	DESTDIR="$pkgdir" cmake --install output

	# Void's /usr/lib64 is a symlink to /usr/lib. ECM may still stage a real
	# usr/lib64 directory because Qt advertises lib64 paths; fold it back so
	# the package neither replaces the symlink nor hides QML imports and
	# plugins from Qt's /usr/lib/qt6 search path.
	if [ -d "$pkgdir/usr/lib64" ] && [ ! -L "$pkgdir/usr/lib64" ]; then
		mkdir -p "$pkgdir/usr/lib"
		cp -a "$pkgdir/usr/lib64/." "$pkgdir/usr/lib/"
		rm -rf "$pkgdir/usr/lib64"
	fi
}
