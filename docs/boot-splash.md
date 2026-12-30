# Boot splash

The installed initramfs runs `peacock-splash --root` after finding ROOT.
It stops the child before mount failure handling or switch_root. L1 starts
its own renderer after early mounts. Both compute the feather phase from
CLOCK_BOOTTIME. Driver resets or VT switches can still interrupt scanout.

The static binary uses Linux fbdev. It accepts the existing PRP positional
arguments. Boot mode handles packed 16, 24 and 32 bit truecolor with up to
eight bits per channel. It honors peacock.fb and otherwise probes fb0 and
fb1 under /dev and /dev/graphics. DRM-only devices without fbdev emulation
continue booting without animation.

## Display ownership

PID 1 sends status updates over a private socket pair. It stops drawing
before starting peacock-oobe and starts a new renderer when the wizard
returns to boot, including a failed setup that will retry next boot.
The wizard keeps the screen until the user continues. A configured flavor
skips that interruption.

The guest and L1 share /run. A flavor launching a custom compositor can
request the display immediately before exec with this shell fragment.

```sh
if [ -r /run/peacock/release-display ]; then
    /bin/sh /run/peacock/release-display || :
fi
```

The helper creates /run/peacock/display-handoff. PID 1 stops the renderer
and removes /run/peacock/splash-active. The helper polls up to 20 times at
25 ms intervals, so a stalled supervisor cannot block the login manager.
No guest has to know a host PID. The signal requests graphics ownership.
It does not certify that the desktop has presented a frame.

Systemd display managers get runtime ExecStartPre drop-ins. Alpine and
OpenRC Arch have an ordered service. Void's hook runs from the display
manager configuration or a runit wrapper. Autologin uses the same display
manager handoff. Older guests without a recognized hook fall back to
flavor-ready. The 90 second boot watchdog remains independent of graphics.
A crash or timeout shows a red warning for about 2.2 seconds before the
available PRP entry runs. A missing renderer is nonfatal.

## Build and preview

From peacock-ports, use a native compiler for the preview. The output is
raw BGRX at the requested dimensions and frame count.

```sh
cc -O2 base/peacock-splash/splash.c -lm -o /tmp/peacock-splash
/tmp/peacock-splash --preview "Starting Debian" 540 1170 150 |
    ffplay -autoexit -f rawvideo -pixel_format bgr0 -video_size 540x1170 -framerate 30 -
cc -O2 tests/boot-splash.c -lm -o /tmp/test-splash && /tmp/test-splash
```

Prefix the preview message with ! for the recovery warning.
The checked-in boot_assets.h avoids extra on-device dependencies. To
regenerate it, run python3 generate.py from base/peacock-splash with
Inkscape, Pillow and AdwaitaSans-Regular.ttf available.

For rollout rebuild peacock-splash, peacock-init, peacock-runtime and
peacock-mkinitfs. The latter carries the template diff against the pinned
upstream commit. Remove the patch and patch dependency when that source
pin includes the change. Rebuild the PRP environment that supplies
mkinitfs and the splash, then regenerate the installed initramfs.
Publish the updated signed desktop blueprints for OpenRC and runit.
Previously configured OpenRC and runit flavors keep their fallback
until their display manager integration is updated.
