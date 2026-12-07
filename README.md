# peacock-ports

Source manifests and on-device blueprints for PeacockOS. Every base-layer
package, device port (kernel + bootloader + firmware/fix-ups), compat shim, and
flavor marker lives here as a `package.toml` under `base/`, `device/`, or
`compat/`. The per-flavor install and first-boot OOBE stages live under
`blueprints/`. The Peacock CLI builds the manifests into `.feather` archives;
the feather package manager (`ftr`) installs them on-device; PRP's
`prp-install` drives the same flow to install the base and the selected
flavor.

> **2026-12-05:** native L2 packages are produced by
> `peacock build-native` from the same `package.toml` + `build.sh`. The old
> `native/` spec tree, `tools/build-native-*.sh`,
> `tools/install-native-packages.sh`, and the hand-maintained native genmirror
> tree remain removed; `build-native` generates each distro's recipe and runs
> its packager inside that flavor's rootfs. Base packages and device ports are
> still built as `.feather` packages in the bwrap sandbox against a PeacockOS
> feather rootfs.

This repo is **manifests + declarative blueprints** — no Go, no C. Build logic
lives in `PeacockProject/Peacock`; on-device install logic in
`PeacockProject/feather`; the recovery/installer front-end in
`PeacockProject/PRP`. Changing schema here without touching those is fine as
long as it stays back-compat.

## How it fits in

```
  peacock-ports/   ◄── you are here
    │
    ├── base/<name>/package.toml      base-layer packages + flavor markers
    ├── device/<name>/package.toml    per-device kernels, firmware, fixups
    ├── device/<name>/device.toml     boot params (Android header offsets)
    ├── compat/<runtime>/package.toml /compat/<runtime>/ rootfs shims
    ├── flavors/<flavor>/aliases.toml guest native dependency maps (not base builds)
    └── blueprints/<flavor>/          install.toml + configure.toml + scripts
        │
        ▼
   Peacock (the CLI) reads manifests, builds them in a bwrap sandbox over a
   minimal PeacockOS rootfs, and produces .feather archives (build-packages) or
   a bootable image (build). PRP fetches the signed .feathers + blueprints from
   genmirror and installs on-device.
```

Sibling repos:

- **[Peacock](../Peacock/)** — Go CLI that builds these ports into `.feather`
  archives and bootable device images, and bootstraps flavor rootfs trees.
- **[feather](../feather/)** — `ftr`, the on-device package manager that
  installs these manifests' outputs.
- **[peacock-mkinitfs](../peacock-mkinitfs/)** — initramfs builder. Built as
  the `base/peacock-mkinitfs` port from this tree.
- **[PRP](../PRP/)** — recovery image and on-device installer. `prp-install`
  reads the `blueprints/<flavor>/install.toml` flow and installs the base +
  flavor from genmirror.

## Quick start

This repo on its own does nothing — you build it with the Peacock CLI:

```sh
# Lint every manifest with stdlib tomllib + check [install].layout is valid.
python3 tools/phase1-verify.py

# Build one port via the Peacock CLI. Peacock resolves this tree through
# $PEACOCK_PORTS_DIR, a ./peacock-ports checkout next to the binary, or an
# auto-clone into ~/.local/var/peacock/peacock-ports.
cd ../Peacock
./peacock build-packages --device oppo-a16 -p linux-oppo-a16

# Produce a distro flavor rootfs for builder/assemble flows.
./peacock bootstrap-flavor --flavor arch --arch aarch64 --out /tmp/arch-rootfs

# Pack it as flavor-<name>-base for ftr/assemble flows.
../peacock-ports/tools/pack-flavor-base.sh \
  --flavor arch --arch aarch64 --out /tmp/peacock-packages
```

There's no host prereq beyond Python 3.11+ for the verifier. The real
prereqs are on the Peacock CLI side (see `Peacock/README.md`).
`peacock doctor` audits those host prerequisites.

## Project layout

```
peacock-ports/
├── base/                       90 manifests: base-layer packages + flavor markers
│   ├── peacock-base/             metapackage (layout=meta): base dependency set
│   ├── peacock-init/             PID 1 supervisor; enters the flavor, supervises ftr-agent
│   ├── peacock-init-wrapper/     prebuilt initramfs /init wrapper
│   ├── peacock-oobe/             first-boot OOBE + headless blueprint applier
│   ├── peacock-net/              base Wi-Fi bring-up before flavor entry
│   ├── feather/                  ftr + ftr-agent + peacock-install
│   ├── flavor-arch/, flavor-alpine/, flavor-debian/   flavor markers (meta)
│   ├── init-openrc/, init-systemd/                    init metapackages (meta)
│   ├── bash/, busybox/, openrc/, sddm/, udev-openrc/, ...   base userland
│   ├── linux-headers{,-6.16.3,-7.2.rc2}/   versioned UAPI headers + pin
│   ├── binutils/, glibc/, gcc/, gmp/, mpfr/, mpc/, isl/, zstd/, musl/
│   ├── cross-gcc-{aarch64,armv7,x86_64}/   freestanding kernel cross compilers
│   └── musl-cross-{aarch64,armv7,x86_64}/  self-contained musl cross toolchains
│
├── device/                     31 manifests: per-device kernels, bootloaders, fix-ups
│   ├── oppo-a16/                 device.toml + device package (MTK MT6765)
│   ├── linux-oppo-a16/           prebuilt kernel for OPPO A16
│   ├── minkernel-oppo-a16/       mk chainloader boot.img
│   ├── xiaomi-daisy/             device.toml + device package (qcom msm8953)
│   ├── linux-xiaomi-daisy/       mainline kernel for daisy
│   ├── minkernel-xiaomi-daisy/   mk chainloader boot.img (qcom msm8953)
│   ├── lk2nd-msm8960/            legacy lk2nd image (samsung-jflte)
│   ├── xiaomi-ginkgo/, samsung-jflte/, qemu-x86_64/   more device families
│   ├── prp-*/                    PRP recovery images
│   ├── firmware-*/               device firmware packages
│   └── …                         display/audio/boot fix-ups
│
├── compat/                     /compat/<runtime>/ rootfs shims
│   └── glibc/                    glibc 2.40 shim for musl-base flavors
│
├── blueprints/                 on-device install + first-boot OOBE
│   ├── index.toml                served flavor list (7 flavors)
│   ├── arch/, debian/, alpine/, fedora/, kali/, opensuse/, void/
│   │   ├── install.toml          PRP: fetch + extract the flavor rootfs
│   │   ├── configure.toml        OOBE/build: account, desktop, DM, locale
│   │   └── *.sh                  signed action scripts
│   └── SCHEMA.md                 blueprint schema reference
│
├── flavors/                    per-flavor guest dependency metadata
│   └── <flavor>/aliases.toml    guest [native] runtime dependency maps
│
├── lib/build/                  shared build harness
│   ├── default.sh                prepare/build/check/package contract
│   └── autotools.sh, make.sh, kernel.sh, bootloader.sh, cross.sh, raw.sh
│
├── tools/                      one-shot migration + CI + publish scripts
│   ├── phase1-migrate.py         idempotent pass adding [install] to ports
│   ├── phase1-verify.py          parse + validate every manifest
│   ├── pack-flavor-base.sh       bootstrap + pack a flavor-<name>-base feather
│   ├── mirror-flavor-rootfs.sh   mirror a distro rootfs + print its digest
│   ├── publish-blueprints.sh     sign + publish blueprints to genmirror
│   ├── publish-images.py         publish PRP/MK images from signed packages
│   ├── image-ci.py               discover + dispatch image builds through pkgd
│   └── apk-tools/                Alpine apk build-env port
│
├── docs/adding-a-device.md     porting walkthrough
├── docs/publishing-images.md  device image hosting + publisher
├── tests/buildlib_test.sh      build-harness tests
├── toolchains.toml             cross-toolchain matrix
├── SCHEMA.md                   canonical package.toml schema reference
└── README.md                   you are here
```

## Schema

Full reference: [`SCHEMA.md`](./SCHEMA.md). At the top level a manifest
declares an install layout in `[install].layout`:

| Layout | Lands at | Owner |
|---|---|---|
| `system` | `/` under the install root (`/`, or `<root>/` with `ftr --root`) | feather — Peacock base layer |
| `app` | `/apps/<name>` | feather — per-app overlay |
| `compat` | `/compat/<runtime>` | feather — alternate-runtime rootfs |
| `meta` | no files; dependencies/hooks only | feather — metapackage |

The tree currently holds 121 manifests under `base/`, `device/`, and `compat/`
(90 base, 30 device, 1 compat), plus the `tools/apk-tools` build-env port.
111 use `layout = "system"`, 9 use `layout = "meta"` (the `peacock-base`,
`peacock-runtime`, `peacock-live`, `linux-headers`, `init-*`, and `flavor-*`
metapackages), and `compat/glibc` is the only `layout = "compat"` port. No `layout = "app"` ports have landed yet — the
schema is reserved for Phase 5. `layout = "peacock"` was retired when the
base became the root filesystem; platform packages now use `layout = "system"`
and install at their final path. See `SCHEMA.md`'s "Worked examples" section.

## Flavors and libc

`libc` is the base build axis. A base package declares
`[package].libc = "glibc"` (the default) or `"musl"`; the value selects the
compiler family from `toolchains.toml`. Both are normal packages in the same
per-arch `peacock` repository. There is no build-flavor alias translation in
the base path: `build_deps` are PeacockOS package names that ftr installs into
the sandbox overlay immediately before the build. The shared `peacock-build`
rootfs supplies only ftr, glibc, and POSIX basics; every other tool a port
invokes must be declared (autotools ports declare `gcc`, `make`, and `gawk`;
make-only ports declare `gcc` and `make`).

The toolchain is flat under `base/`. UAPI headers are versioned
(`linux-headers-6.16.3`, `linux-headers-7.2.rc2`) and built from the matching
kernel source; the exact-name `linux-headers` metapackage pins the native
toolchain to one of them, and `gcc` depends on it. Kernel ports advertise
`linux`, `linux-prp`, and
`linux-headers` virtuals at their own version, but install no headers.
`cross-gcc-<arch>` are freestanding kernel cross compilers (no target libc);
`musl-cross-<arch>` carry a self-contained musl sysroot and provide the
unqualified `musl-gcc`/`musl-g++` wrappers only for the repository's own
architecture. See `Peacock/docs/design/peacockos-build-environment.md` section 5.1
and `SCHEMA.md` for the full contract.

Guest flavors (`blueprints/<flavor>/`) are the distros installed under
`/flavors/<flavor>` and entered by `peacock-init`. Blueprints exist for Arch,
Debian, Alpine, Fedora, Kali, openSUSE, and Void; `blueprints/index.toml` is
the served flavor list. `peacock bootstrap-flavor` currently produces rootfs
trees for Arch, Debian, and Alpine.

The former native L2 package selection (`flavors/<flavor>/native-packages.toml`
plus `native/<flavor>/` specs) was removed on 2026-12-02.
`peacock build-native` now generates a native package from the port's existing
`package.toml` + `build.sh`: it stages the payload with the shared phase
library and runs `makepkg`, `abuild`, `dpkg-deb`, `rpmbuild`, or `xbps-create`
inside a rootfs made from the flavor's install blueprint. Each distro's CI
remains the publisher/signer of record; local runs are for development and
verification. `flavors/<flavor>/aliases.toml` supplies both the build-dep
`[aliases]` and the native runtime `[native]` dependency maps.

Each `blueprints/<flavor>/{configure,install}.toml` carries the same `[native]`
table (`repo_base`, `channel`, `key_name`, `key_sha256`) pointing at that
flavor's native repo. A dedicated hidden `native` stage (`native.sh`) adds the
repo and its pinned signing key in both phases: after `prep-base` during PRP
install, and after `account` in OOBE. It runs before `desktop` on every flavor,
so packages supplied by the native repo (Void's Phosh and Plasma Mobile, and
the Peacock mobile helpers) resolve without a second repo setup. The hidden
`mobile` stage then installs the Peacock mobile helpers (`peacock-mobile-de`,
`peacock-mobile-autologin`, `peacock-mobile-lockscreen`) after the desktop.

The desktop and login dropdowns come from the signed shared catalog
`blueprints/catalog/desktops.toml`, not from per-flavor option lists. It offers
the full session set on every flavor (`none`, XFCE, KDE Plasma, GNOME, Phosh,
Plasma Mobile, GNOME Mobile, Sway), with GDM available as a login manager
everywhere, and carries the per-flavor distro/native package sets plus the
preview metadata for the future selection UI. The GPU-dependent sessions are
hidden unless the signed `accel` capability probe finds a DRM render node, and
each desktop stage re-checks the exported capability before installing.
openSUSE sources Phosh from the pinned PinePhone OBS repo; Void builds Phosh,
Phoc, Phosh Mobile Settings, Phrog, Squeekboard, and Plasma Mobile in its
native repo.

### Native repo signing

`build-native` builds packages; it does not sign a repository. The mobile
stage verifies what the channel publishes, so each flavor's publisher must
emit the detached signatures its package manager checks:

| flavor | signatures to publish |
|--------|-----------------------|
| arch | `<pkg>.sig` for every package (`repo-add --sign` also signs the DB, which `DatabaseOptional` does not require) |
| alpine | `abuild-sign` each `.apk` **and** `APKINDEX.tar.gz`; the public key must be named `peacock-native.rsa.pub` because that name is embedded in the signature |
| debian, kali | a signed `InRelease` (or `Release` + `Release.gpg`) covering `Packages`/`Packages.gz` |
| fedora | signed RPMs; dnf verifies packages with `gpgcheck=1` |
| opensuse | signed RPMs **and** `repodata/repomd.xml` (`repomd.xml.asc`); zypper refuses unsigned metadata |
| void | `xbps-rindex -S` each `.xbps` and `xbps-rindex -s` the repo; publish `<pkg>.xbps.sig2` |

Alpine also uses the abuild layout: `APKINDEX.tar.gz` and arch packages under
`<channel>/<arch>/`, noarch packages under `<channel>/noarch/`, with the
channel root in `/etc/apk/repositories`. Void is the only flavor with no
HTTPS-only fallback: xbps rejects unsigned remote repositories, so `[native]`
must pin a key before the mobile stage can run.

   Guest flavors share the base's `peacock-admin` GID (5000). `peacock-init`
   starts `ftr-agent` on L1 and copies `peacock-install` into the flavor, so a
   member of that group can manage base-layer packages without leaving the
   guest; `peacock-install sync` refreshes the L1 index on demand. Every
   flavor account blueprint creates the same group/GID; keep it in sync with
   `AGENT_ADMIN_GID` in `feather/src/agent.c`.

## Where to go next

- **Adding a new device** —
  [`docs/adding-a-device.md`](./docs/adding-a-device.md).
- **Manifest schema** — [`SCHEMA.md`](./SCHEMA.md). Includes worked examples
  for every `[install].layout` value.
- **Install/OOBE blueprints** — [`blueprints/SCHEMA.md`](./blueprints/SCHEMA.md).
- **Cross-repo backlog** — `Peacock/BACKLOG.md` (sibling repo).
- **CLI that consumes these manifests** —
  [`Peacock/README.md`](../Peacock/README.md).

## Tools

`tools/phase1-migrate.py` ran the one-shot mechanical pass adding `[install]`
to every existing manifest; it is idempotent and safe to re-run.
`tools/phase1-verify.py` parses every manifest with stdlib `tomllib` and
asserts a valid `[install].layout`. Useful as a CI check; the
`BACKLOG.md` "CI / automation" section calls it out as the minimum lint job
for this repo.

`tools/pack-flavor-base.sh` wraps `peacock bootstrap-flavor` into a
`flavor-<name>-base` feather for builder/assemble flows (PRP uses the signed
`install.toml` rootfs tarball instead); `tools/mirror-flavor-rootfs.sh`
mirrors a distro rootfs tarball onto genmirror and prints the URL + digest for
a flavor's `install.toml`; `tools/publish-blueprints.sh` signs and publishes
the blueprint tree.

## License

TODO. No `LICENSE` file ships here. The Peacock CLI is unlicensed today;
feather is GPL-3.0. The manifests in this tree are configuration data with
no clear original authorship beyond the upstream source URLs they reference,
but a project-wide license decision is owed.

## Contributing

TODO. No `CONTRIBUTING.md` yet. Until one lands:

- One commit per port; subject line `<area>: <subject>` (`device:`, `base:`,
  `compat:`, `flavors:`, `blueprints:`, `schema:`, `docs:`, `tools:`).
- `python3 tools/phase1-verify.py` must pass.
- New schema keys must be optional and parsers must accept unknown keys
  (forward-compat — see `SCHEMA.md`'s "Parser expectations" section).
