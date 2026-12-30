# Choosing a flavor at startup

The base scans /flavors before staging any guest. A single installed flavor
starts immediately. With several, the splash yields the display to the
peacock-oobe boot menu. Each row shows a desktop, Console or First-time
setup when that information is available.

Tap a row to boot it once. Touching elsewhere pauses the timer, including
when scrolling. Open Boot settings to select a default and adjust the delay
from 1 to 30 seconds. Save settings applies the changes and restarts the
countdown. Cancel restarts it with the old settings.

The default is /etc/peacock/active-flavor, also used by PRP. The delay is
/etc/peacock/boot-menu-seconds and defaults to six seconds. If the saved
flavor is missing, the first installed ID in lexical order is selected.
The current boot's choice is in /run/peacock/active-flavor. Both the base
and guest use this value for ftr flavor. OOBE loads the selected root's
blueprint and its per-flavor setup state.

PID 1 passes display names and subtitles to peacock-oobe --boot-menu over
argv. The menu uses a private sequenced-packet socket on descriptor 3.
It reports liveness every second and sends indices into that boot's list.
Only PID 1 writes settings. It validates the selection and delay before
acknowledging a save. If the menu cannot start, cannot open touch input,
exits unexpectedly or stops responding for eight seconds, the base
continues with the default. The guest boot watchdog starts after the menu
and any setup wizard finish.

## Build and test

Update peacock-init, peacock-oobe and feather together. The installed
initramfs and kernel need no change for the chooser. The firmware picker
and PRP remain separate.

Run the Go tests from base/peacock-init with `go test ./...`. From the
ports checkout, set LVGL_DIR to the LVGL 9.6.0 source tree and run
`tests/boot-menu.sh` for synthetic touchscreen tests. Pass an absolute
output prefix to save the two 540 by 1140 RGB565 frames.

The boot menu uses Adwaita Sans with the included license. Its LVGL font
sources use lv_font_conv 1.5.3 at 18 px regular and 24 and 38 px weight 580,
with conversion options recorded in the generated files. The 48 by 56
RGB565 mark is a downsample of the splash renderer's peacock.
