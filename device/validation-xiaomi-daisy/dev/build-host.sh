#!/usr/bin/env bash
# Host simulator build for the Peacock hardware validation UI.
#
# Produces dev/build/prp-validation-host, an SDL2 window at the daisy logical
# resolution (540x1140). --shot writes a PPM using LVGL's snapshot API, so
# screenshots work under xvfb-run without reading the SDL surface.
#
# Usage:
#   dev/build-host.sh                 # build
#   xvfb-run -a dev/build-host.sh run --shot out.ppm --view home
#
# LVGL source resolution: $LVGL_DIR, then ../.cache/lvgl-9.6.0, then
# /tmp/opencode/lvgl-ref/lvgl-9.6.0, then a download from GitHub.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
BUILD="$HERE/build"
mkdir -p "$BUILD"

LVGL_TAG="${LVGL_TAG:-v9.6.0}"
LVGL_VER="${LVGL_TAG#v}"

if [[ -n "${LVGL_DIR:-}" && -d "$LVGL_DIR" ]]; then
  :
elif [[ -d "$HERE/.cache/lvgl-$LVGL_VER" ]]; then
  LVGL_DIR="$HERE/.cache/lvgl-$LVGL_VER"
elif [[ -d "/tmp/opencode/lvgl-ref/lvgl-$LVGL_VER" ]]; then
  LVGL_DIR="/tmp/opencode/lvgl-ref/lvgl-$LVGL_VER"
else
  mkdir -p "$HERE/.cache"
  TAR="$HERE/.cache/lvgl-$LVGL_TAG.tar.gz"
  [[ -f "$TAR" ]] || curl -L --fail -o "$TAR" \
    "https://codeload.github.com/lvgl/lvgl/tar.gz/refs/tags/$LVGL_TAG"
  tar -xzf "$TAR" -C "$HERE/.cache"
  LVGL_DIR="$HERE/.cache/lvgl-$LVGL_VER"
fi

[[ -f "$LVGL_DIR/include/lvgl/lvgl.h" ]] || {
  echo "error: LVGL source not found at $LVGL_DIR" >&2
  exit 1
}

CC="${CC:-cc}"
OUT="$BUILD/prp-validation-host"

mapfile -t LVGL_SRCS < <(find "$LVGL_DIR/src" -type f -name '*.c' | sort)

SRCS=(
  "${LVGL_SRCS[@]}"
  "$ROOT/validation_main.c"
  "$ROOT/validation_ui.c"
  "$ROOT/capabilities.c"
  "$ROOT/probe.c"
  "$ROOT/toml.c"
  "$ROOT/pk_mono_12.c"
  "$ROOT/pk_mono_14.c"
  "$ROOT/pk_mono_20.c"
)

CFLAGS=(
  -std=gnu99 -O2 -g
  -D_GNU_SOURCE
  -DSB_SIMULATOR=1
  -DLV_USE_SDL=1
  -DLV_USE_SNAPSHOT=1
  -DLV_CONF_INCLUDE_SIMPLE=1
  -I"$ROOT"
  -I"$LVGL_DIR/include"
  -I"$LVGL_DIR/src"
  $(pkg-config --cflags sdl2)
)

echo "build-host: LVGL $LVGL_TAG at $LVGL_DIR"
"$CC" "${CFLAGS[@]}" "${SRCS[@]}" \
  $(pkg-config --libs sdl2) -lm -lpthread -o "$OUT"

echo "build-host: $OUT"
ls -lh "$OUT"

if [[ "${1:-}" == "run" ]]; then
  shift
  exec "$OUT" "$@"
fi
