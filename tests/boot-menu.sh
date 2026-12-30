#!/bin/sh
# LVGL_DIR must point to an extracted LVGL 9.6 source tree.
set -eu
cd "$(dirname "$0")/.."
: "${LVGL_DIR:?Set LVGL_DIR to the LVGL 9.6 checkout}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
ui=base/peacock-oobe
find "$LVGL_DIR/src" -name '*.c' > "$tmp/sources"
"${CC:-cc}" -std=c11 -D_GNU_SOURCE -DLV_CONF_INCLUDE_SIMPLE=1 -Os \
    -I"$ui" -I"$LVGL_DIR/include" -I"$LVGL_DIR/src" \
    @"$tmp/sources" tests/boot-menu.c "$ui"/boot_font_*.c \
    -lm -lpthread -o "$tmp/boot-menu"
"$tmp/boot-menu" "$@"
