# peacock-ports

Source manifests and on-device blueprints for PeacockOS. Every base-layer
package, device port (kernel + bootloader + firmware/fix-ups), compat shim, and
flavor marker lives here as a `package.toml` under `base/`, `device/`, or
`compat/`. The per-flavor install and first-boot OOBE stages live under
`blueprints/`. The Peacock CLI builds the manifests into `.feather` archives;
the feather package manager (`ftr`) installs them on-device; PRP's
`prp-install` drives the same flow to install the base and the selected
flavor. Flavor-native L2 packages live under `native/` and are built for the
flavor's own package manager in that distro's CI by
`tools/build-native-arch.sh` (Arch) and `tools/build-native-alpine.sh`
(Alpine); genmirror only hosts the signed output. Each flavor selects which
of those packages its rootfs gets in `flavors/<flavor>/native-packages.toml`;
`tools/install-native-packages.sh` installs the selection with the flavor's
package manager (Alpine first).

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
    ├── flavors/<flavor>/aliases.toml per-build-flavor build_deps translation
    ├── native/<flavor>/<pkg>.toml    native L2 package specs (flavor PM repos)
    └── blueprints/<flavor>/          install.toml + configure.toml + scripts
        │
        ▼
   Peacock (the CLI) reads manifests, builds them in a chroot, and produces
   .feather archives (build-packages) or a bootable image (build). PRP fetches
   the signed .feathers + blueprints from genmirror and installs on-device.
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

# Produce a distro flavor rootfs for the on-device flavor layer.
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
├── base/                       45 manifests: base-layer packages + flavor markers
│   ├── peacock-base/             metapackage (layout=meta): base dependency set
│   ├── peacock-init/             PID 1 supervisor; enters the flavor, supervises ftr-agent
│   ├── peacock-init-wrapper/     prebuilt initramfs /init wrapper
│   ├── peacock-oobe/             first-boot OOBE + headless blueprint applier
│   ├── peacock-net/              base Wi-Fi bring-up before flavor entry
│   ├── feather/                  ftr + ftr-agent + peacock-install
│   ├── flavor-arch/, flavor-alpine/, flavor-debian/   flavor markers (meta)
│   ├── init-openrc/, init-systemd/                    init metapackages (meta)
│   ├── bash/, busybox/, openrc/, sddm/, udev-openrc/, ...   base userland
│   └── …                         toolchain and platform helpers
│
├── device/                     30 manifests: per-device kernels, bootloaders, fix-ups
│   ├── oppo-a16/                 device.toml + device package (MTK MT6765)
│   ├── linux-oppo-a16/           prebuilt kernel for OPPO A16
│   ├── minkernel-oppo-a16/       mk chainloader boot.img
│   ├── xiaomi-daisy/             device.toml + device package (qcom msm8953)
│   ├── linux-xiaomi-daisy/       mainline kernel for daisy
│   ├── lk2nd-msm8953/            lk2nd secondary bootloader image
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
├── flavors/                    per-flavor aliases + native L2 selections
│   ├── <flavor>/aliases.toml    build_deps + [native] runtime dependency maps
│   └── <flavor>/native-packages.toml  native L2 selection (base/desktop groups)
│
├── native/                     native L2 package specs (flavor PM repos)
│   ├── README.md                 layout + conventions
│   ├── arch/<pkg>.toml           Arch metadata; payload stays in the port
│   └── alpine/<pkg>.toml         Alpine metadata; payload stays in the port
│
├── lib/build/                  shared build harness
│   ├── default.sh                prepare/build/check/package contract
│   └── autotools.sh, make.sh, kernel.sh, bootloader.sh, raw.sh
│
├── tools/                      one-shot migration + CI + publish scripts
│   ├── phase1-migrate.py         idempotent pass adding [install] to ports
│   ├── phase1-verify.py          parse + validate every manifest
│   ├── build-native-arch.sh      build + sign an Arch L2 package from a port
│   ├── build-native-alpine.sh    build + sign an Alpine L2 package from a port
│   ├── native_packages.py        read/validate flavors/<flavor>/native-packages.toml
│   ├── native_deps.py            resolve [native] dependency maps for producers
│   ├── install-native-packages.sh install a flavor's selected native L2 packages
│   ├── pack-flavor-base.sh       bootstrap + pack a flavor-<name>-base feather
│   ├── mirror-flavor-rootfs.sh   mirror a distro rootfs + print its digest
│   ├── publish-blueprints.sh     sign + publish blueprints to genmirror
│   └── apk-tools/                Alpine apk build-env port
│
├── docs/adding-a-device.md     porting walkthrough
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

The tree currently holds 77 manifests under `base/`, `device/`, and `compat/`
(46 base, 30 device, 1 compat), plus the `tools/apk-tools` build-env port.
70 use `layout = "system"`, 6 use `layout = "meta"` (the `peacock-base`,
`init-*`, and `flavor-*` metapackages), and `compat/glibc` is the only
`layout = "compat"` port. No `layout = "app"` ports have landed yet — the
schema is reserved for Phase 5. `layout = "peacock"` was retired when the
base became the root filesystem; platform packages now use `layout = "system"`
and install at their final path. See `SCHEMA.md`'s "Worked examples" section.

## Flavors

Two different "flavor" axes live in this repo:

1. **Build flavors** (`flavors/<flavor>/aliases.toml`) map a port's canonical
   `build_deps` entry (an Arch package name today) to the right package name
   in each distro build chroot. When the Peacock CLI runs
   `peacock build --flavor debian`, it translates each port's `build_deps`
   through `flavors/debian/aliases.toml` before invoking `apt-get install`.
   `flavors/arch/aliases.toml` is the canonical identity map. The same file's
   `[native]` table maps the canonical runtime dependency names used by native
   L2 specs (`native/<flavor>/`) to that flavor's packages; an empty value
   drops the dependency.
2. **Guest flavors** (`blueprints/<flavor>/`) are the distros installed under
   `/flavors/<flavor>` and entered by `peacock-init`. Blueprints exist for
   Arch, Debian, Alpine, Fedora, Kali, openSUSE, and Void; `blueprints/index.toml`
   is the served flavor list. `peacock bootstrap-flavor` currently produces
   rootfs trees for Arch, Debian, and Alpine.

   Each flavor also declares which native L2 packages its rootfs should get in
   `flavors/<flavor>/native-packages.toml` (groups `base` and `desktop`). The
   signed install/OOBE blueprints carry the native repo + key in their
   `[native]` table, and the flavor's package manager installs that selection
   on device. `tools/install-native-packages.sh` is the host-side build/test
   equivalent. This is separate from the `[native]` dependency map above: the
   selection names Peacock packages, while the map translates their native
   dependencies. Native packages are never delivered through feather.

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
the blueprint tree. `tools/install-native-packages.sh` installs the packages
selected in `flavors/<flavor>/native-packages.toml` with the flavor's own
package manager for host-side builds and tests; on device, the signed
blueprint's `[native]` table + stage do the same inside the flavor.
`tools/native_packages.py --check` validates every selection against its
`native/<flavor>/` spec.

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
