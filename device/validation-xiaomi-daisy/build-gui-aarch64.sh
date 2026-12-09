#!/usr/bin/env bash
# Build the standalone Peacock hardware-validation binary for aarch64.
#
# Invoked by build.sh inside the package source tree (the pinned PRP tarball
# plus the flat validation sources). Downloads LVGL 9.6.0 into the package
# OUT_DIR, then cross-compiles a static musl aarch64 binary with zig cc.
#
# The output path is deliberate: PRP's assemble-rootfs-feather.sh packs
# $OUT_DIR/tools/gui-out/$ARCH/prp-gui as the prp-gui feather, and the initramfs
# session launcher execs /usr/bin/prp-gui. Dropping the validation binary there
# makes the validation image launch this UI instead of PRP's, without touching
# a single PRP source file.
#
# usage: build-gui-aarch64.sh <source-root> <out-dir> [zig-target]
set -euo pipefail

ROOT="$1"
OUT_DIR="$2"
ZIG_TARGET="${3:-aarch64-linux-musl}"

LVGL_TAG="${LVGL_TAG:-v9.6.0}"
LVGL_VER="${LVGL_TAG#v}"
SRC_DIR="$OUT_DIR/tools/validation-src"
LVGL_DIR="$SRC_DIR/lvgl-$LVGL_VER"
OUT_BIN="$OUT_DIR/tools/gui-out/aarch64/prp-gui"

mkdir -p "$SRC_DIR" "$(dirname "$OUT_BIN")"

if [[ ! -d "$LVGL_DIR" ]]; then
  echo "validation: downloading LVGL $LVGL_TAG"
  TAR="$SRC_DIR/lvgl-$LVGL_TAG.tar.gz"
  [[ -f "$TAR" ]] || curl -L --fail -o "$TAR" \
    "https://codeload.github.com/lvgl/lvgl/tar.gz/refs/tags/$LVGL_TAG"
  tar -xzf "$TAR" -C "$SRC_DIR"
fi
[[ -f "$LVGL_DIR/include/lvgl/lvgl.h" ]] || {
  echo "error: LVGL source missing at $LVGL_DIR" >&2
  exit 1
}

mapfile -t LVGL_SRCS < <(find "$LVGL_DIR/src" -type f -name '*.c' | sort)
[[ "${#LVGL_SRCS[@]}" -gt 0 ]] || {
  echo "error: no LVGL sources under $LVGL_DIR/src" >&2
  exit 1
}

SRCS=(
  "${LVGL_SRCS[@]}"
  "$ROOT/validation_main.c"
  "$ROOT/validation_ui.c"
  "$ROOT/capabilities.c"
  "$ROOT/probe.c"
  "$ROOT/toml.c"
  "$ROOT/prp_fbdev.c"
  "$ROOT/pk_mono_12.c"
  "$ROOT/pk_mono_14.c"
  "$ROOT/pk_mono_20.c"
)

echo "validation: compiling static $ZIG_TARGET validation UI (LVGL $LVGL_TAG)"
zig cc -target "$ZIG_TARGET" -static -Os \
  -ffunction-sections -fdata-sections -Wl,--gc-sections \
  -std=gnu99 -D_GNU_SOURCE -DLV_CONF_INCLUDE_SIMPLE=1 \
  -I"$ROOT" -I"$LVGL_DIR/include" -I"$LVGL_DIR/src" \
  "${SRCS[@]}" -lm -lpthread -o "$OUT_BIN"

if command -v llvm-strip >/dev/null 2>&1; then
  llvm-strip "$OUT_BIN" 2>/dev/null || true
elif command -v strip >/dev/null 2>&1; then
  strip "$OUT_BIN" 2>/dev/null || true
fi

file "$OUT_BIN"
ls -lh "$OUT_BIN"
