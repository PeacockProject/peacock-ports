#!/bin/sh
# buildlib_test.sh — unit tests for the lib/build phase model: default.sh
# helpers, the type libs (autotools/make/bootloader/kernel/raw), and the
# override mechanism a port's build.sh relies on. make/configure are stubbed
# so nothing is actually compiled; we assert the phases call the right things
# and that a build.sh can override ONE step and reuse the rest via default_*.
#
# Run from the peacock-ports root: ./tests/buildlib_test.sh
set -u

LIB="$(cd "$(dirname "$0")/.." && pwd)/lib/build"
[ -f "$LIB/default.sh" ] || { echo "buildlib_test: lib/build not found at $LIB" >&2; exit 2; }

fails=0
fail() { echo "  FAIL: $*" >&2; fails=$((fails + 1)); }
ok()   { echo "  ok: $*"; }

# --- peacock_extract strips the leading top-level dir (strip=1) ---
test_extract() {
	t=$(mktemp -d)
	mkdir -p "$t/top/sub"; echo hi > "$t/top/sub/f.txt"
	( cd "$t" && tar -czf src.tar.gz top )
	( cd "$t" && . "$LIB/default.sh" && strip=1 && peacock_extract src.tar.gz ) 2>/dev/null
	[ -f "$t/sub/f.txt" ] && ok "peacock_extract strips the top dir" \
		|| fail "peacock_extract: expected $t/sub/f.txt"
	rm -rf "$t"
}

# --- default_prepare no-ops (no error) when there is no source tarball ---
test_prepare_no_tarball() {
	t=$(mktemp -d)
	if ( cd "$t" && . "$LIB/default.sh" && default_prepare ) 2>/dev/null; then
		ok "default_prepare no-ops with no tarball"
	else
		fail "default_prepare errored with no tarball"
	fi
	rm -rf "$t"
}

# --- the override model: build.sh package() reuses default_install + adds a step ---
test_autotools_override() {
	t=$(mktemp -d); bin="$t/bin"; log="$t/calls.log"
	mkdir -p "$bin" "$t/build" "$t/pkg"
	cat > "$bin/make" <<EOF
#!/bin/sh
echo "make \$*" >> "$log"
EOF
	cat > "$t/build/configure" <<EOF
#!/bin/sh
echo "configure \$*" >> "$log"
EOF
	chmod +x "$bin/make" "$t/build/configure"
	# A port that's standard-except-the-install-step:
	cat > "$t/build.sh" <<'EOF'
package() {
	default_install
	: > "$pkgdir/EXTRA_RAN"
}
EOF
	out=$(
		PATH="$bin:$PATH"
		pkgname=demo; pkgver=1.0
		srcdir="$t"; builddir="$t/build"; pkgdir="$t/pkg"; jobs=2; prefix=/usr
		. "$LIB/default.sh"
		. "$LIB/autotools.sh"
		. "$t/build.sh"
		run_phases 2>&1
	)
	[ $? -eq 0 ] || fail "run_phases failed: $out"
	grep -q '^configure --prefix=/usr' "$log" || fail "default_configure didn't run ./configure --prefix (log: $(cat "$log" 2>/dev/null))"
	grep -q '^make -j2' "$log"                || fail "default_compile didn't run 'make -j2'"
	grep -q 'make install DESTDIR=' "$log"    || fail "default_install (reused by the override) didn't run 'make install'"
	[ -f "$t/pkg/EXTRA_RAN" ]                  || fail "the package() override's extra step didn't run"
	ok "autotools override: configure+compile ran, default_install reused, extra step ran"
	rm -rf "$t"
}

# --- peacock_die exits non-zero ---
test_die() {
	if ( . "$LIB/default.sh" && peacock_die boom ) 2>/dev/null; then
		fail "peacock_die returned 0"
	else
		ok "peacock_die exits non-zero"
	fi
}

# --- every type lib provides the build()/package() entry points ---
test_entrypoints() {
	for tl in autotools make bootloader kernel raw; do
		if ( . "$LIB/default.sh"; [ -f "$LIB/$tl.sh" ] && . "$LIB/$tl.sh"
		     command -v build >/dev/null && command -v package >/dev/null ); then
			ok "$tl: build() + package() defined"
		else
			fail "$tl.sh: build()/package() not defined"
		fi
	done
}

# --- kernel type: two-pass build is incremental, never cleans between passes ---
test_kernel_two_pass() {
	t=$(mktemp -d); bin="$t/bin"; log="$t/calls.log"; tree="$t/build"
	mkdir -p "$bin" "$tree"
	cat > "$bin/make" <<'EOF'
#!/bin/sh
echo "make $*" >> "$CALLS"
for a in "$@"; do
	case "$a" in
		Image)
			n=$(cat "$TREE/.imgcount" 2>/dev/null || echo 0)
			n=$((n + 1))
			echo "$n" > "$TREE/.imgcount"
			mkdir -p "$TREE/arch/arm64/boot"
			printf 'IMG%s' "$n" > "$TREE/arch/arm64/boot/Image"
			;;
		qcom/test.dtb)
			mkdir -p "$TREE/arch/arm64/boot/dts/qcom"
			printf 'DTB' > "$TREE/arch/arm64/boot/dts/qcom/test.dtb"
			;;
		modules)
			: > "$TREE/.modules_built"
			;;
		modules_install)
			root=""
			for x in "$@"; do
				case "$x" in
					INSTALL_MOD_PATH=*) root=${x#INSTALL_MOD_PATH=} ;;
				esac
			done
			mkdir -p "$root/lib/modules/test"
			printf 'ko' > "$root/lib/modules/test/mod.ko"
			;;
	esac
done
exit 0
EOF
	chmod +x "$bin/make"
	# Compression stub: pass the Image through so the staged bytes identify the
	# build that produced them, and record the invocation.
	cat > "$bin/lz4" <<'EOF'
#!/bin/sh
echo "lz4 $*" >> "$CALLS"
for a in "$@"; do last="$a"; done
cat "$last"
EOF
	chmod +x "$bin/lz4"
	printf 'CONFIG_MODULES=y\n' > "$tree/config-os"
	printf '# CONFIG_MODULES is not set\n' > "$tree/config-prp"
	if ! out=$(
		PATH="$bin:$PATH"
		export TREE="$tree" CALLS="$log"
		cd "$tree"
		srcdir="$tree"; builddir="$tree"; pkgdir="$tree/stage"; jobs=2
		kernel_dtb="qcom/test"
		kernel_config="$tree/config-os"
		prp_kernel_config="$tree/config-prp"
		. "$LIB/default.sh"
		. "$LIB/kernel.sh"
		default_build
	) 2>&1; then
		fail "kernel two-pass build failed: $out"
	fi
	if grep -qE '(^| )clean$' "$log" 2>/dev/null; then
		fail "kernel helper ran make clean between passes"
	else
		ok "kernel two-pass: no make clean between passes"
	fi
	if [ "$(grep -c '^lz4 -l -9 -c' "$log" 2>/dev/null)" = 2 ]; then
		ok "kernel two-pass: both images LZ4-compressed"
	else
		fail "kernel two-pass: expected two LZ4 invocations"
	fi
	[ "$(cat "$tree/stage/boot/zImage" 2>/dev/null)" = "IMG1" ] \
		&& ok "kernel two-pass: OS image staged before PRP pass" \
		|| fail "kernel two-pass: OS image was overwritten"
	[ "$(cat "$tree/stage-prp/boot/zImage" 2>/dev/null)" = "IMG2" ] \
		&& ok "kernel two-pass: PRP image is the second build" \
		|| fail "kernel two-pass: PRP image wrong"
	[ -f "$tree/stage/boot/dtbs/qcom/test.dtb" ] \
		&& ok "kernel two-pass: OS DTB staged" \
		|| fail "kernel two-pass: OS DTB missing"
	[ -f "$tree/stage-prp/boot/dtbs/qcom/test.dtb" ] \
		&& ok "kernel two-pass: PRP DTB staged" \
		|| fail "kernel two-pass: PRP DTB missing"
	[ "$(cat "$tree/stage/boot/config" 2>/dev/null)" = "CONFIG_MODULES=y" ] \
		&& ok "kernel two-pass: OS config preserved" \
		|| fail "kernel two-pass: OS config changed"
	[ "$(cat "$tree/stage-prp/boot/config" 2>/dev/null)" = "# CONFIG_MODULES is not set" ] \
		&& ok "kernel two-pass: PRP config staged" \
		|| fail "kernel two-pass: PRP config wrong"
	[ -f "$tree/stage/usr/lib/modules/test/mod.ko" ] \
		&& ok "kernel two-pass: modules staged from pass 1" \
		|| fail "kernel two-pass: modules missing"
	[ ! -e "$tree/stage-prp/usr" ] \
		&& ok "kernel two-pass: PRP tree has no modules" \
		|| fail "kernel two-pass: PRP tree unexpectedly has modules"
	rm -rf "$t"
}

# --- kernel type: kernel_compress=gzip keeps gzip-only bootloaders working ---
test_kernel_compress_gzip() {
	t=$(mktemp -d); bin="$t/bin"; log="$t/calls.log"; tree="$t/build"
	mkdir -p "$bin" "$tree"
	cat > "$bin/make" <<'EOF'
#!/bin/sh
echo "make $*" >> "$CALLS"
for a in "$@"; do
	case "$a" in
		Image)
			mkdir -p "$TREE/arch/arm64/boot"
			printf 'IMG' > "$TREE/arch/arm64/boot/Image"
			;;
		qcom/test.dtb)
			mkdir -p "$TREE/arch/arm64/boot/dts/qcom"
			printf 'DTB' > "$TREE/arch/arm64/boot/dts/qcom/test.dtb"
			;;
	esac
done
exit 0
EOF
	chmod +x "$bin/make"
	cat > "$bin/gzip" <<'EOF'
#!/bin/sh
echo "gzip $*" >> "$CALLS"
for a in "$@"; do last="$a"; done
printf 'GZ'
cat "$last"
EOF
	chmod +x "$bin/gzip"
	printf 'CONFIG_MODULES=y\n' > "$tree/config"
	if ! out=$(
		PATH="$bin:$PATH"
		export TREE="$tree" CALLS="$log"
		cd "$tree"
		srcdir="$tree"; builddir="$tree"; pkgdir="$tree/stage"; jobs=1
		kernel_dtb="qcom/test"
		kernel_config="$tree/config"
		kernel_compress="gzip"
		. "$LIB/default.sh"
		. "$LIB/kernel.sh"
		default_build
	) 2>&1; then
		fail "kernel gzip override failed: $out"
	fi
	[ "$(cat "$tree/stage/boot/zImage" 2>/dev/null)" = "GZIMG" ] \
		&& ok "kernel gzip override: gzip compression used" \
		|| fail "kernel gzip override: wrong zImage"
	if grep -q '^gzip -n -9 -c' "$log" 2>/dev/null && ! grep -q '^lz4 ' "$log" 2>/dev/null; then
		ok "kernel gzip override: lz4 not invoked"
	else
		fail "kernel gzip override: compressor selection wrong"
	fi
	rm -rf "$t"
}

test_extract
test_prepare_no_tarball
test_autotools_override
test_die
test_entrypoints
test_kernel_two_pass
test_kernel_compress_gzip

if [ "$fails" -eq 0 ]; then
	echo "buildlib_test.sh: PASS"
else
	echo "buildlib_test.sh: FAIL ($fails)"; exit 1
fi
