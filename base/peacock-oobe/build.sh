# shellcheck shell=sh
# peacock-oobe — one static musl binary: the headless --apply blueprint core AND the LVGL/fbdev
# first-boot UI. Mirrors PRP's build-gui.sh device build: fetch LVGL 9, compile it with the vendored
# UI sources (prp_fbdev, fonts, oobe_wizard, oobe_uimain) + the blueprint engine, all static via
# zig cc. v9 ships evdev/fbdev/SDL in-tree, so lv_drivers is gone. Port sources are flat (the
# builder copies only top-level files into the chroot).
LVGL_TAG="v9.6.0"

build() {
  case "${ARCH:-arm64}" in
    arm64|aarch64)          ZIG_TARGET=aarch64-linux-musl ;;
    arm|armv7|armv7h|armhf) ZIG_TARGET=arm-linux-musleabihf ;;
    x86_64|amd64)           ZIG_TARGET=x86_64-linux-musl ;;
    *)                      ZIG_TARGET="${ARCH}-linux-musl" ;;
  esac
  export HOME=/tmp ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache ZIG_LOCAL_CACHE_DIR=/tmp/zig-cache

  echo "peacock-oobe: fetching LVGL ${LVGL_TAG}"
  curl -L --fail -o lvgl.tar.gz "https://codeload.github.com/lvgl/lvgl/tar.gz/refs/tags/${LVGL_TAG}"
  tar -xzf lvgl.tar.gz
  LVGL_DIR=$(find . -maxdepth 1 -type d -name 'lvgl-*' | head -1)
  [ -d "$LVGL_DIR" ] || { echo "lvgl source missing"; exit 1; }

  # v9 include layout: public headers in include/, sources in src/. Keep lv_conf.h
  # in its own include root so LV_CONF_INCLUDE_SIMPLE finds it.
  INC=include
  rm -rf "$INC"; mkdir -p "$INC"
  cp -a lv_conf.h "$INC/lv_conf.h"

  LVGL_SRCS=$(find "$LVGL_DIR/src" -type f -name '*.c' | sort)
  [ -n "$LVGL_SRCS" ] || { echo "lvgl sources not found"; exit 1; }

  echo "peacock-oobe: compiling (static ${ZIG_TARGET})"
  # shellcheck disable=SC2086
  zig cc -target "$ZIG_TARGET" -static -Os -ffunction-sections -fdata-sections \
    -Wl,--gc-sections -std=c11 -D_GNU_SOURCE -DLV_CONF_INCLUDE_SIMPLE=1 \
    -I"$INC" -I"$LVGL_DIR/include" -I"$LVGL_DIR/src" -I. \
    $LVGL_SRCS \
    prp_fbdev.c pk_serif_30.c pk_serif_44.c pk_mono_16.c pk_mono_20.c \
    oobe_wizard.c oobe_uimain.c prp_net_ui.c prp_touch.c \
    blueprint.c toml.c bp_verify.c tweetnacl.c main.c \
    -lm -lpthread \
    -o peacock-oobe
}

package() {
  install -Dm755 peacock-oobe "$pkgdir/sbin/peacock-oobe"
}
