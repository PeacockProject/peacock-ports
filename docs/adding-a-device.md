# Adding a new device to peacock-ports

A walkthrough of bringing up a fresh phone under PeacockOS: which ports under
`peacock-ports/device/` are required, how they relate, and how to iterate when
the first boot inevitably fails. The worked examples at the end — `oppo-a16`
(MediaTek MT6765), `xiaomi-daisy` (Qualcomm MSM8953), and `xiaomi-ginkgo`
(Qualcomm SM6125, no lk2nd) — are the canonical patterns for those boot
stacks.

The mental model to keep in mind: **PeacockOS is the base root filesystem**.
The device port installs the kernel, firmware, and quirks into that base; the
distro (Arch, Debian, Alpine, …) is a guest flavor under `/flavors/<flavor>`
entered by `peacock-init`. A device port never owns `/usr` or a distro's init
system.

This doc only describes what is already in the tree. Where something is
under-documented in the actual ports, it is flagged inline as a **TODO**
rather than guessed at.

## 1. Prerequisites

On the host:

- A Linux host with passwordless `sudo`. The Peacock CLI uses `sudo` for
  chroot, loop-device, and mount setup.
- The Peacock CLI toolchain — see `Peacock/README.md`. Run
  `peacock doctor` to audit the host; it checks the compiler, chroot, qemu,
  flash, and loop-device prerequisites and exits non-zero when something
  required is missing:

  ```sh
  ./peacock doctor
  ./peacock doctor --device <name>   # adds device-family probes
  ./peacock doctor --json            # machine-readable
  ```

- `fastboot` (Android platform tools) for fastboot devices, or `heimdall` for
  Samsung Download Mode. The builder GUI provisions both in an Alpine flash
  chroot; manual flashing uses whichever the device needs.
- `adb` is convenient but optional.
- A serial / UART cable if the SoC exposes one — invaluable for early-boot
  failures. On devices with no exposed UART, PRP recovery is the primary
  debug channel.

On the device:

- Unlocked bootloader. Method varies wildly by OEM — Xiaomi requires an
  account + waiting period, OnePlus / OPPO require `fastboot oem unlock` or
  vendor-specific tools, Samsung Knox-fused devices may be unrecoverable.
- Either fastboot mode access (`adb reboot bootloader` or a hardware key
  combo), OR a writable recovery/boot partition you can flash. Without one of
  the two there is no way in.

## 2. Identify the device

Before opening an editor, collect:

| Question | Where to find it |
|---|---|
| SoC | XDA threads, GSMArena, `/proc/cpuinfo` from any working Android shell. |
| Bootloader stack | Qualcomm: stock `aboot` / Little Kernel. MediaTek: preloader + LK. Samsung: Download Mode / heimdall. |
| Partition table | `cat /proc/partitions` on a working Android; `parted` or `sfdisk` can dump the GPT. Note A/B slots and whether a separate `recovery` partition exists. |
| Stock boot.img layout | `unpack_bootimg` on the stock `boot.img`: gives the `base`, `kernel_offset`, `ramdisk_offset`, etc. that go into `device.toml`. |
| Kernel version that boots stock | Decompress the stock kernel and run `strings | grep "Linux version"`. |
| Mainline support status | The [postmarketOS device wiki](https://wiki.postmarketos.org/), kernel.org, and the SoC's mainline fork (e.g. `msm8953-mainline/linux`). |

Pick a device codename. The convention in this tree is OEM shortcode joined
with a model token: `oppo-a16`, `xiaomi-daisy`, `samsung-jflte`. The codename
becomes the directory name, the PRP target name, and the suffix of
`device-<codename>`, so choose it once and use it everywhere. (The in-tree
`jflte` target is the current exception; see §3.5.)

## 3. The minimum port set

A device that can boot and be installed from PRP needs these ports:

```
device/
├── <name>/
│   ├── device.toml               arch, SoC, flash method, boot geometry
│   ├── package.toml              device-<name>: deps + runtime package set
│   ├── build.sh                  optional; stage per-device files
│   └── status.toml               optional; curated public support status
│
├── linux-<name>/                 OS kernel
│   ├── package.toml              source + build type
│   ├── build.sh                  optional; device knobs / custom build
│   └── config, config-prp, ...   optional; checked-in kernel configs
│
├── <bootloader>/                 one of:
│   ├── minkernel-<name>/         per-device MinKernel chainloader (MTK + qcom)
│   └── lk2nd-msm8960/            legacy qcom lk2nd image (samsung-jflte only)
│
└── prp-<name>/                   PRP recovery image (installer + rescue)
```

Optional but common:

```
device/
├── firmware-<name>/              vendor blobs extracted into /lib/firmware
├── <name>-display-fix/           OpenRC/Xorg/panel quirks
├── <name>-debug-netssh/          sshd-over-USB for early-boot debug
└── <name>-sddm-quirk/            SDDM workarounds
```

A PRP-trimmed kernel is not a separate port: it is a subpackage of the OS
kernel port, built on a second pass from the same source tree (see §3.3).

A device with no bootloader and no recovery port is still buildable as a
system image (`peacock build`); the flash-set path simply returns nothing for
it. PinePhone and x86 targets are in that category.

### 3.1 `device/<name>/device.toml`

Boot-time parameters. The Peacock CLI parses this to drive `mkbootimg`, the
flash tool selection, the builder GUI support matrix, and flash-set
resolution. A complete example, based on `device/oppo-a16/device.toml`:

```toml
[device]
name = "OPPO A16"
architecture = "aarch64"           # aarch64 | armv7 (armv7h in packaging)
soc = "mt6765"                     # SoC codename (also legacy lk2nd-<soc> resolution)
status = "testing"                 # stable | testing | experimental | partial | unsupported
flash_method = "fastboot-bootimg"  # fastboot-bootimg | heimdall-bootimg

# Optional support matrix surfaced by the peacock-builder GUI.
# Values: ok | partial | none. Add "<key>_note" for user-facing context.
[support]
touch = "ok"
wifi = "partial"
wifi_note = "Driver loads + associates; throughput is low."
bluetooth = "none"

[boot]
cmdline = ""                       # extra kernel cmdline; ok to leave empty
generate_bootimg = true            # build the Android boot.img

[boot.android]                     # Android boot.img header geometry
base           = "0x40078000"
page_size      = 2048
kernel_offset  = "0x00008000"
ramdisk_offset = "0x11a88000"
second_offset  = "0xbff88000"
tags_offset    = "0x07808000"

[quirks]
keep_fb_refresher_with_dm = false
xorg_force_vt1            = false
use_fb_refresher          = false
legacy_rootfs_ext4        = false
```

Get the `[boot.android]` values from `unpack_bootimg` on the stock boot.img.
Wrong offsets are the #1 cause of a silent-brick first boot — the device
accepts the image, fastboot reports success, and nothing comes up.

`flash_method` selects the **first-stage** flash tool only: a value starting
with `heimdall` uses heimdall (Samsung Download Mode), anything else uses
fastboot. Once the Peacock bootloader is on the device, later flashing goes
through fastboot.

`soc` is still used by the flash-set resolver for legacy Qualcomm lk2nd ports.
`ResolveFlashSet` prefers a per-device `minkernel-<name>` port (daisy, ginkgo,
oppo-a16) and only falls back to an SoC-wide `lk2nd-<soc>` port when no
MinKernel port exists. The only remaining lk2nd target is `lk2nd-msm8960` for
samsung-jflte; new Qualcomm ports should ship MinKernel instead.

The `[quirks]` table is parsed in `Peacock/internal/manifest/manifest.go` and
consumed by `Peacock/internal/pipeline/` (initramfs, rootfs, and image
assembly). New quirk additions land in the Go side and propagate by example.

### 3.2 `device/<name>/package.toml`

This is `device-<codename>`, the package PRP installs at `/` and the builder
uses to assemble the image. It uses `layout = "system"` even when it ships no
files: it is part of the base root filesystem namespace, and its dependencies
are resolved by ftr.

```toml
[package]
name = "device-xiaomi-daisy"
version = "1.0.0"
description = "Xiaomi Mi A2 Lite device package"
# Runtime dependencies ftr installs with the device package (PRP install).
# Bootloaders stay in the metapackage so ftr can update them on an installed
# system; the generator also gets a stand-alone image under genmirror.
depends = ["linux-xiaomi-daisy", "firmware-xiaomi-daisy", "minkernel-xiaomi-daisy"]

[install]
layout = "system"

[build]
# Local ports the builder must build first.
dependencies = ["linux-firmware", "linux-xiaomi-daisy", "firmware-xiaomi-daisy"]

# Runtime package set for the rootfs. Pick one init flavor or provide both.
dependencies_openrc = ["filesystem", "glibc", "bash", "openrc", "udev-openrc", ...]
# dependencies_systemd = ["base"]
```

The three dependency lists are not interchangeable:

- `depends` — feather runtime dependencies installed with `device-<name>`.
- `build.dependencies` — local `peacock-ports` packages the builder must build
  before assembling the image.
- `build.dependencies_openrc` / `dependencies_systemd` — distro packages added
  to the rootfs package list for that init flavor.

A fileless device package can leave out `build.sh`; a package that ships
seat-init, SDDM, or Xorg files provides `build.sh` with a `package()` hook
(see `device/xiaomi-daisy/build.sh`).

`device/<name>/status.toml` is optional. It powers the public status page and
the wiki widget; the schema lives in `peacock-ports/device/STATUS.md`. Build/flash
geometry belongs in `device.toml`, not there.

### 3.2.1 Flavor-facing device files: the base device overlay

Some device quirks are consumed by the guest distro, not by the base: udev
rules, Xorg snippets, and similar files. The base's own `/etc` is **not**
visible inside a flavor — `peacock-init` shares only `/apps`, `/compat`,
`/data`, `/dev`, and `/run` — so staging them in the device package's `/etc`
does nothing for the running desktop.

Stage flavor-facing files under `usr/lib/peacock/device/rootfs/<path>` in the
device package instead. `peacock-init` mounts that base-owned tree at
`/run/peacock/device` (which the flavor already sees) and projects every
regular file as a symlink into the active flavor root before the flavor's init
starts. The projection is idempotent, records what it owns in
`/var/lib/peacock/device-overlay.list`, removes stale links when a base
package drops a file, and never overwrites a path already owned by the flavor.
This keeps device support in the base layer: do **not** copy a device quirk
into every `blueprints/<flavor>/` script.

Init-system-specific services are the exception: they are not portable across
systemd, OpenRC, and runit, so keep those in the flavor's own packaging (or a
dedicated native package) rather than the generic overlay.

### 3.3 Kernel: `device/linux-<name>/package.toml`

Two patterns are in the tree:

**Kernel build type.** Set `type = "kernel"` and supply the device knobs in
`build.sh`:

```sh
# device/linux-oppo-a16/build.sh
kernel_defconfig="${OPPO_A16_DEFCONFIG:-oppo6765_defconfig}"
kernel_dtb="mediatek/oppo6765_20379"
```

The shared `peacock-ports/lib/build/kernel.sh` then runs
`defconfig → olddefconfig → Image → compressed zImage + DTB → stage`. It
compresses the Image into `boot/zImage` with an LZ4 legacy frame by default
(MinKernel's qcom stage0 decodes that several times faster than inflate). A
bootloader with a frozen gzip-only decompressor sets `kernel_compress="gzip"`
in `build.sh` — `linux-oppo-a16` does, because MediaTek's stage0 only inflates
gzip. The LZ4 path fails the build when the compressed kernel exceeds
MinKernel's 32 MiB staging cap. It stages:

```
stage/boot/zImage              compressed kernel image (LZ4 legacy by default)
stage/boot/dtbs/<vendor>/<dtb> device tree
stage/boot/config              resolved .config
stage/usr/lib/modules/...      modules when CONFIG_MODULES=y
```

`kernel_config` / `kernel_dtb` / `kernel_compress` / `prp_kernel_config` can
also be declared in `package.toml`; `build.sh` is the place for per-device
config or DTS fixups (`kernel_prepare_tree`, `kernel_configure`,
`prp_configure`).

**Raw script.** Set `type = "raw"` and provide a `build.sh` (or an inline
`build.script`) that stages the same layout. `linux-xiaomi-daisy` is the
canonical example: it builds a mainline msm8953 kernel, patches the daisy DTS
in-tree, installs modules under `stage/lib/modules`, and writes
`stage/boot/zImage` + `stage/boot/dtbs/qcom/msm8953-xiaomi-daisy.dtb`.
`linux-xiaomi-ginkgo` uses a `build.sh` with a checked-in `ginkgo_defconfig`
for its vendor-style mainline tree, plus a second `config-prp` pass that
stages `stage-prp/` for the `linux-xiaomi-ginkgo-prp` subpackage.

The hard artifact contract is **`stage/boot/zImage` plus at least one
`.dtb`** under `stage/boot/dtbs/`. When it reuses a cached kernel package,
`peacock build` refuses one with no DTB; a fresh build will still emit
extlinux without an `fdt` directive, which normally fails to boot. Also stage
`stage/boot/config`; PRP's `check-kernel-config.sh` reads it.

Kernel modules are packaged now. Put them where the base's busybox `modprobe`
and install-time `depmod` look (the daisy port uses `stage/lib/modules`), and
do not ship dangling `build`/`source` symlinks. The image build runs `depmod`
after installing the kernel package.

#### PRP-trimmed kernels

PRP needs a recovery kernel with the storage, display, input, and networking
drivers built in. In this tree that is always a subpackage of the OS kernel
port, built from the same source tree in one recipe, in this order:

1. Configure and build the full OS kernel, then stage its image, DTB,
   `boot/config`, and modules in `$pkgdir`. Modules are built here only.
2. Reconfigure the same tree with `config-prp` and build the all-built-in
   recovery kernel into `stage-prp/`. The harness packages that tree as the
   `<name>-prp` subpackage.

The shared kernel build type uses the same compression for both passes
(`kernel_compress`, LZ4 legacy by default); there is no reason to make recovery
pay the gzip decode cost on a bootloader that can do LZ4.

Set `prp_kernel_config` (and optionally `prp_configure`) in the main kernel
port. Do not run `make clean` between the passes: the second pass is an
incremental rebuild on the warm tree, and kbuild's config-dependency tracking
recompiles only the objects the PRP config invalidates. The recipe therefore
pays for one source extraction and reuses unchanged object files. Staging the
OS payload before reconfiguring also keeps the `CONFIG_MODULES=y` → n switch
from stranding it.

This is the standard for all future kernel ports. `linux-xiaomi-daisy` and
`linux-xiaomi-ginkgo` are the reference implementations; both declare
`prp_kernel_config = "config-prp"` and stage the recovery kernel at
`stage-prp/boot/zImage`.

Do not add a separate `linux-<name>-prp` port. Both kernels come from one
source tree, one download, and one toolchain; a second port duplicates the
source pin and can silently drift from the OS kernel. The recovery image still
names `<name>-prp` in its `build_dep_packages` (or in PRP's `KERNEL_PACKAGE`),
but that name now resolves to the subpackage.

### 3.4 Bootloader

**MediaTek: `device/minkernel-<name>/`.** The port pulls
`PeacockProject/MinKernel` and uses `type = "bootloader"`. `build.sh` only
names the make target and output:

```sh
make_target="bootimg-nokernel DEVICE=oppo-a16"
image="out/bootimg/mk-oppo-a16-boot.img"
artifact="mk-oppo-a16-boot.img"
```

The shared `lib/build/bootloader.sh` extracts, runs `make`, and installs the
image at `stage/usr/share/peacock/bootloaders/`. mk is a kernel-less Android
boot image flashed into the recovery/boot slot; it stages the real kernel
from fastboot or a known partition.

**Qualcomm (daisy/MSM8953): `device/minkernel-xiaomi-daisy/`.** MinKernel
also supports Qualcomm through the same `type = "bootloader"` flow. The qcom
stage0 tree is shared with SM6125, so the port passes both the SoC family and
the device name:

```sh
make_target="bootimg-nokernel SOC=qcom DEVICE=daisy"
image="out/bootimg/mk-daisy-boot.img"
artifact="mk-daisy-boot.img"
```

mk is flashed to the boot partition; ABL loads it as the boot image and mk
chainloads the kernel from the nested Peacock `peacock_boot` partition.

**Legacy Qualcomm: `device/lk2nd-<soc>/`.** lk2nd is kept only for
samsung-jflte (`lk2nd-msm8960`). New Qualcomm ports use MinKernel (above);
`lk2nd-msm8953` was removed once daisy moved to MinKernel. The legacy image is
SoC-wide and auto-detects the device at runtime via DT probing:

```sh
# device/lk2nd-msm8960/build.sh
make_args="TOOLCHAIN_PREFIX=arm-none-eabi-"
make_target="lk2nd-msm8960"
image="build-lk2nd-msm8960/lk2nd.img"
artifact="lk2nd-msm8960.img"
```

The Peacock lk2nd fork adds more than a boot logo: a Peacock boot menu,
GPT/partition probing so lk2nd can find the nested Peacock layout, extlinux
changes that allow booting without a separately supplied DTB (ATAGS fallback),
A/B handling that uses `boot_a` when there is no recovery partition, and
device trees such as Samsung jflte. See `lk2nd_peacock/README.md`.

Bootloader packages can ship a `hooks/post-install.sh`. lk2nd/minkernel hooks
flash their staged image only when PRP exports `PEACOCK_BOOT_DEV`; an
off-device `ftr install` is a no-op that just stages the file.

### 3.5 PRP recovery: `device/prp-<name>/`

The recovery port wraps the PRP build and stages the result under
`/usr/share/peacock/recovery/`:

- `prp-<name>-recovery.img` — the Android boot image PRP boots from.
- `prp-<name>-rootfs.img` — the `PRP_ROOTFS` overlay, only for split
  (non-monolithic) configs.

The port needs a matching `PRP/configs/<name>.env`. Typical fields, using
`xiaomi-daisy.env` as the example:

```sh
TARGET_NAME="xiaomi-daisy"
TARGET_ARCH="aarch64"
KERNEL_PACKAGE="linux-xiaomi-daisy-prp"
FLASH_METHOD="fastboot-bootimg"
ROOTFS_IMAGE="$HOME/.local/var/peacock/xiaomi-daisy.img"
```

`KERNEL_PACKAGE` is the PRP-trimmed kernel (`<os-kernel>-prp`, or the OS
kernel when the port has no separate PRP variant). `RECOVERY_BLOCK` is only
needed by `adb-dd` configs such as `oppo-a16` and `jflte`; fastboot configs
address partitions by name.

`TARGET_NAME` is also the codename baked into PRP's `device.conf`. PRP's
`prp-install` installs `device-<codename>`, so **`TARGET_NAME` must match the
device port directory name**. The jflte target currently uses
`TARGET_NAME="jflte"` while its device port is `samsung-jflte`; on-device
install for that target needs the mapping aligned first.

The port's `build.sh` runs PRP's make targets verbatim:

```sh
make initramfs TARGET=<name> OUT_DIR="$OUT_DIR"
make bootimg    TARGET=<name> OUT_DIR="$OUT_DIR"
# split configs only:
make overlay    TARGET=<name> OUT_DIR="$OUT_DIR"
```

List the PRP kernel and static busybox in `build_dep_packages` so they are
ftr-installed into the build chroot before PRP builds; the PRP build reads
them from `/boot/zImage` and `/usr/bin/busybox`. Set `PRP_MONOLITHIC_INITRAMFS=1`
for configs that embed the PRP rootfs into the initramfs and skip the overlay
image (oppo-a16, xiaomi-daisy, xiaomi-ginkgo, qemu-x86_64). jflte is split;
build its separate `prp-rootfs.img` with `make overlay` and package it next to
the recovery image. **TODO:** the in-tree `prp-samsung-jflte` port currently
stages only the recovery image, so the overlay is a manual step for that
target.

### 3.6 Optional fix-up ports

- **`firmware-<name>/`** — extracts vendor blobs from a stock dump and
  installs them at `/lib/firmware/...`. Required if mainline lacks the
  WiFi/BT/GPU firmware; some devices boot far enough without it to be worth
  deferring.
- **`<name>-display-fix/`** — OpenRC service + Xorg config that runs at boot
  to coax the display pipeline into a working state.
  `device/oppo-a16-display-fix/` is the canonical MTK example: MTKFB
  DECOUPLE workarounds, Mali render-only DRM removal, VT-switch wrapper.
  Qualcomm DRM/KMS devices need much less; see
  `samsung-jflte-display-fix` and `samsung-jflte-fbdev-compat`.
- **`<name>-debug-netssh/`** — sshd-over-USB for early-boot debug. Pattern in
  `xiaomi-daisy-debug-netssh`.
- **`<name>-sddm-quirk/`** — SDDM/display-manager workarounds (for example
  forcing a legacy rootfs mode).

## 4. Worked examples

### 4.1 oppo-a16 (MTK MT6765, from-source vendor kernel)

```
device/
├── oppo-a16/
│   ├── device.toml         aarch64, soc=mt6765, Android boot.img geometry
│   └── package.toml        device-oppo-a16: kernel + openrc runtime set
├── linux-oppo-a16/
│   ├── package.toml        type="kernel", pinned MTK 4.19 vendor source
│   └── build.sh            kernel_defconfig + kernel_dtb knobs
├── minkernel-oppo-a16/
│   ├── package.toml        type="bootloader", MinKernel source
│   └── build.sh            bootimg-nokernel DEVICE=oppo-a16
├── prp-oppo-a16/
│   ├── package.toml        PRP source + build deps
│   └── build.sh            make initramfs/bootimg TARGET=oppo-a16
└── oppo-a16-display-fix/
    └── package.toml        MTKFB / Xorg / compositor workarounds
```

The kernel is **built from source** from
`PeacockProject/android_kernel_oppo_mt6765` at a pinned commit. The port is
marked unverified: the MTK 4.19 vendor build may need iteration on defconfig
or DTS. The MTK boot story is: flash `mk-oppo-a16-boot.img` once into the
recovery/boot slot; on every reboot mk runs first and stages the Peacock
kernel from fastboot or a known partition.

### 4.2 xiaomi-daisy (qcom MSM8953, mainline kernel)

```
device/
├── xiaomi-daisy/
│   ├── device.toml         aarch64, soc=msm8953, xorg_force_vt1=true
│   ├── package.toml        device-xiaomi-daisy: kernel + firmware + mk
│   ├── build.sh            daisy seat-init / SDDM / Xorg files
│   └── status.toml         curated public status
├── linux-xiaomi-daisy/
│   ├── package.toml        type="raw", mainline v6.16.3-r0
│   ├── config              OS kernel config
│   ├── config-prp          PRP-trimmed kernel config
│   └── build.sh            DTS fixups, Image.gz + DTB, modules, pass 2
├── minkernel-xiaomi-daisy/
│   ├── package.toml        type="bootloader", MinKernel source
│   └── build.sh            bootimg-nokernel SOC=qcom DEVICE=daisy
├── prp-xiaomi-daisy/
│   ├── package.toml        PRP source; build_dep_packages includes
│   │                       linux-xiaomi-daisy-prp + busybox
│   └── build.sh            make initramfs/bootimg (monolithic config)
├── firmware-xiaomi-daisy/
│   └── package.toml        vendor blob installer
└── firmware-qcom-adreno-a530/
    └── package.toml        GPU firmware
```

The qcom boot story: flash `mk-daisy-boot.img` to the boot partition. ABL
loads mk as the boot image, and mk finds the nested Peacock `BOOT` partition,
reads extlinux, and chainloads the kernel; its built-in fastboot stays
available from the menu. The old `lk2nd-msm8953` port is gone; the only
remaining lk2nd target is `lk2nd-msm8960` for samsung-jflte.

`linux-xiaomi-daisy` is one port that produces two kernels: the full OS
kernel (`config`, staged as `zImage`) and the PRP-trimmed recovery kernel
(`config-prp`, staged under `stage-prp/boot/zImage` and packaged as the
`linux-xiaomi-daisy-prp` subpackage). There is no separate
`linux-xiaomi-daisy-prp` port directory.

### 4.3 xiaomi-ginkgo (qcom SM6125, one port / two kernels)

`xiaomi-ginkgo` is the no-lk2nd, appended-DTB example. `linux-xiaomi-ginkgo`
is one port that produces both kernels: the OS kernel from `ginkgo_defconfig`
(`boot/Image.gz` plus the DTB) and the PRP-trimmed recovery kernel from
`config-prp` (`stage-prp/boot/zImage`, packaged as the
`linux-xiaomi-ginkgo-prp` subpackage). There is no separate
`linux-xiaomi-ginkgo-prp` port. The recovery image is built from
`PRP/configs/xiaomi-ginkgo.env`, whose `KERNEL_PACKAGE` names the subpackage.

SM6125 has no lk2nd port and its stock ABL does not patch a separately passed
DTB, so the PRP subpackage concatenates the DTB onto `zImage`; the OS kernel
package stages `Image.gz` plus the DTB. This is the pattern to copy when a
device cannot use lk2nd.

## 5. Building

The slow inner loop is the kernel. Build just the ports you are editing:

```sh
cd Peacock
./peacock build-packages --device <name> -p linux-<name>
```

Add `--with-deps` to walk local manifest dependencies, or `--rebuild` to
ignore cached artifacts. Artifacts land in:

```
<workdir>/packages/<arch>/<name>-<version>-<rel>-<arch>.feather
```

`<workdir>` is the directory chosen by `peacock init` (default
`~/.local/var/peacock`).

Build the complete system image:

```sh
./peacock build --device <name> --init openrc --flavor arch
```

Outputs:

- `<workdir>/<name>.img` — a GPT disk image with a `BOOT` ext2 partition
  (kernel, initramfs, DTB, extlinux) and a `ROOT` ext4 partition (Peacock
  base + `/flavors/<flavor>`).
- `<workdir>/boot.img` — the Android boot image, when the device profile sets
  `generate_bootimg = true`.

`peacock build` does **not** build the bootloader or PRP recovery. The
flash-set path used by the builder GUI builds those separately through
`pipeline.BuildFlashSet` and finds the staged images under
`stage/usr/share/peacock/{bootloaders,recovery}/*.img`. The same ports can be
built directly with `build-packages`:

```sh
./peacock build-packages --device <name> -p minkernel-<name> -p prp-<name>
# legacy Samsung jflte:
./peacock build-packages --device samsung-jflte -p lk2nd-msm8960 -p prp-samsung-jflte
```

The first build of a new device will usually fail in at least one port.
Successful ports are cached, so iterate one port at a time.

Once the `prp-*` and `minkernel-*` packages are published, expose their
stand-alone images:

```sh
tools/publish-images.py
```

They appear under
`https://genmirror.peacockos.org/edge/images/{prp,mk}/<device>/current/`.
See [`publishing-images.md`](./publishing-images.md) for the layout and
verification commands.

## 6. First boot

The supported end-user flow is PRP's on-device installer:

1. Build or obtain the bootloader and PRP recovery images.
2. Put the device in its flash mode. For Qualcomm and MTK, flash the
   per-device `mk-<name>-boot.img` into the boot/recovery slot. Legacy
   samsung-jflte still flashes `lk2nd-msm8960.img` with
   `heimdall flash --BOOT ...`.
3. Flash the PRP recovery image into the recovery partition (or the slot PRP
   is configured to use).
4. Boot PRP. Connect the device to a network, open the install wizard, pick
   the target disk and distro flavor, and run the install.
5. `prp-install` writes a nested GPT inside the selected container, installs
   `peacock-base` + `device-<codename>` at `/`, fetches the flavor's signed
   `install.toml` blueprint into `/flavors/<flavor>`, writes
   `/etc/peacock/active-flavor`, flashes the bootloader through its package
   post-install hook, and stages kernel + initramfs + DTB + `extlinux.conf`
   into `peacock_boot`.
6. Reboot. `peacock-init` becomes PID 1, enters the flavor, and the first-boot
   OOBE asks for account, hostname, desktop, display manager, and timezone.

For kernel iteration you can skip the installer and fastboot-stage a fresh
`boot.img` directly. Once the kernel settles, flash it to `peacock_boot` from
PRP to avoid re-staging on every boot.

What to expect on a successful boot:

- `peacock-splash` within a few seconds.
- Kernel log → initramfs → `peacock-init` → flavor init.
- The flavor's display manager (SDDM, etc.) once the OOBE is complete.

If none of that happens:

- **PRP** — boot recovery and use its framebuffer GUI, USB/RNDIS networking,
  adb, SSH, and partition tools. `peacock-init` also falls back into PRP when
  the active flavor crashes or misses `/run/peacock/flavor-ready`.
- **ramoops** — kernel pstore. A panic before `switch_root` lands at
  `/sys/fs/pstore/console-ramoops-0`; PRP mounts pstore.
- **UART** — if the SoC exposes it, this is the only view of pre-kernel or
  early-bootloader failures.
- **lk2nd log** — from fastboot: `fastboot oem log && fastboot get_staged
  output.txt`.
- **MTK fastboot** — re-enter fastboot from the mk stage menu.

## 7. Iteration loop

The fast inner loop:

1. Edit `package.toml`, `build.sh`, or a checked-in kernel config.
2. `./peacock build-packages --device <name> -p <port>`.
3. Flash or stage the result:
   - MTK: `fastboot boot <new-boot.img>` to re-stage without re-flashing.
   - Qualcomm: `fastboot boot <kernel.img>` or flash to `peacock_boot`.
4. Read PRP / UART / `dmesg` over USB.
5. Repeat.

For PRP changes, rebuild only the recovery port:

```sh
./peacock build-packages --device <name> -p prp-<name> --rebuild
```

## 8. Common pitfalls

- **Missing bootloader port.** The flash-set resolver prefers
  `minkernel-<name>`. Only legacy devices fall back to `lk2nd-<soc>` (which
  needs `soc` in `device.toml`) or `lk2nd-<name>`. A new Qualcomm device with
  no `minkernel-<name>` port silently drops the bootloader from the flash set.

- **PRP target name does not match the device codename.** `prp-install`
  installs `device-<DEVICE_CODENAME>`, where `DEVICE_CODENAME` comes from
  PRP's `TARGET_NAME`. A target named `jflte` cannot install a device port
  named `samsung-jflte`. Keep the names aligned (the jflte target is the
  known exception in-tree).

- **Wrong Android boot.img offsets.** The device fastboot-flashes the image,
  returns success, and never reaches kernel decompression. Re-verify
  `[boot.android]` against `unpack_bootimg` of the stock boot.img; pay
  particular attention to `base` and `page_size` (2048 on older SoCs, 4096 on
  newer ones).

- **No DTB staged.** extlinux gets no `fdt` directive. lk2nd can fall back to
  ATAGS when the device provides them, but most kernels still need the right
  DTB; otherwise it aborts with "No DTB configured". Stage a canonical DTB under
  `stage/boot/dtbs/` and, for raw ports, name it after the device codename so
  `discoverKernelDTB` can find it. The helper lives in
  `Peacock/internal/pipeline/helpers.go` (not `cmd/peacock/build.go`); it
  scores candidate DTBs against tokens from the device name. A device name
  that does not tokenize into the DTB filename gets the wrong DTB — rename
  the staged DTB to include the codename tokens.

- **Kernel modules missing from the rootfs.** Modules are packaged now, but
  only if the port stages them. If `CONFIG_MODULES=y` and the touch or WiFi
  driver is a module, verify the `.ko` files are in the kernel package and
  that `depmod` ran. The daisy port hard-fails the build if `wcn36xx.ko` is
  missing, which catches the classic "0 .ko" regression.

- **A/B devices with no recovery partition.** Stock ABL may expose only
  `boot_a`/`boot_b`. PRP's `prp-boot-target` reads the active slot from `misc`
  and targets `boot_<slot>`. The legacy lk2nd split-boot path still uses
  `FASTBOOT_AB_LK2ND_SPLIT_BOOT`, `FASTBOOT_BOOT_PARTITION`, and
  `FASTBOOT_LK2ND_PARTITION`; MinKernel systems do not use those flags.

- **Bootloader hooks appear to do nothing.** They only flash when
  `PEACOCK_BOOT_DEV` is set. Off-device `ftr install` stages the image and
  exits without touching a block device; that is intentional.

- **MTK SCP timeout.** mk's stage0 can take long enough that the sensor
  coprocessor hits its boot timeout and crashes. MinKernel has SCP-reinit
  work for this handoff; see `Peacock/BACKLOG.md` ("Boot stack" → "mk SCP
  reinit") for status.

- **PRP USB transfer speed is slow.** Pushing a large rootfs over USB can
  crawl. Use PRP's SSH/SCP path or install from the network instead of
  copying a tarball by hand.

## 9. References

- **`peacock-ports/SCHEMA.md`** — full manifest schema, including the
  `[install]` table and worked examples for each layout.
- **`peacock-ports/device/oppo-a16/device.toml`** — MTK `device.toml` with a
  full support matrix and Android boot.img geometry.
- **`peacock-ports/device/xiaomi-daisy/device.toml`** — qcom `device.toml`.
  Note `soc = "msm8953"` and `xorg_force_vt1 = true` (daisy needs Xorg held on
  VT1 because of MSM DRM behaviour).
- **`peacock-ports/device/linux-oppo-a16/`** — from-source vendor kernel using
  the `kernel` build type.
- **`peacock-ports/device/linux-xiaomi-daisy/`** — mainline kernel with DTS
  fixups, modules, and a PRP-trimmed subpackage. Good copy-paste base for a
  mainline port.
- **`peacock-ports/device/linux-xiaomi-ginkgo/`** — kernel source with checked-in
  `ginkgo_defconfig` and `config-prp`; one port producing the OS kernel and the
  `linux-xiaomi-ginkgo-prp` subpackage (no-lk2nd, appended-DTB pattern).
- **`peacock-ports/device/minkernel-oppo-a16/`** — MTK bootloader port.
- **`peacock-ports/device/minkernel-xiaomi-daisy/`** — qcom MinKernel bootloader
  port, including the PRP-gated post-install flash hook.
- **`peacock-ports/device/lk2nd-msm8960/`** — legacy qcom SoC-wide bootloader
  port for samsung-jflte.
- **`peacock-ports/device/prp-xiaomi-daisy/`** — PRP recovery port for the
  monolithic daisy config. **`prp-oppo-a16/`** is the same shape;
  **`prp-samsung-jflte/`** targets the split jflte config but stages only the
  recovery image (build its overlay separately).
- **`PRP/README.md`** — PRP install model, targets, build targets, GUI,
  debug boot, and SSH/SCP.
- **`PRP/initramfs/rootfs/usr/bin/prp-install`** — authoritative six-step
  on-device install flow.
- **`Peacock/internal/pipeline/helpers.go`** — `discoverKernelDTB` (DTB
  selection) and `stageExtlinuxBootAssets` (extlinux emission).
- **`Peacock/internal/ports/flashset.go`** — flash-set resolution
  (`minkernel-<dev>`, `lk2nd-<soc>`, `prp-<dev>`, PRP kernel variant).
- **`Peacock/task.md`** — per-device porting checklist. Update it as you go.
- **`Peacock/BACKLOG.md`** — cross-repo backlog, including boot-stack and PRP
  papercuts.
