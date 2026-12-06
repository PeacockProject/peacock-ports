# peacock-ports `package.toml` schema

**Back-compat:** every existing port in this tree keeps working without changes.
All keys added by the Phase 1 meta-distro migration are optional, and every
manifest now carries `[install].layout` — `"system"` for file-bearing ports,
`"meta"` for metapackages, and `"compat"` for the glibc shim. Parsers must keep
accepting manifests without an `[install]` table (the resolver defaults to
`"system"`).

PeacockOS base packages declare their target C library with
`[package].libc` — `"glibc"` (default) or `"musl"`. `libc` is the only build
axis: it selects the compiler family from `toolchains.toml`, not a rootfs or a
package channel. The retired `[package].flavor` build axis is kept only for
guest/compat metadata and back-compat parsing.

This document is the canonical reference for what a `peacock-ports/<area>/<name>/package.toml`
file may contain. Parsers should accept unknown keys without erroring (forward-compat).

---

## Top-level tables

A manifest is a TOML document with the following tables. `[package]`,
`[install]`, and `[build]` are present across the current tree; `[provides]`
and `[conflicts]` are optional.

| Table | Required | Purpose |
|---|---|---|
| `[package]` | yes | Identity + metadata (name, version, description). |
| `[install]` | yes (new ports) | Where the package files land at install time. Defaults applied for legacy ports. |
| `[build]` | yes | How to fetch + build the source tree. |
| `[native]` | no | Metadata for `peacock build-native` (license, URL, native deps). |
| `[provides]` | no | Capability slots this port satisfies. |
| `[conflicts]` | no | Other ports this port cannot co-install with. |

---

## `[package]`

Identity and metadata.

| Key | Type | Status | Meaning |
|---|---|---|---|
| `name` | string | existing | Port name. Must be unique within `peacock-ports/`. |
| `version` | string | existing | Upstream version. Free-form, but should sort sensibly. |
| `pkgrel` | string | **new (optional)** | Distro package release suffix (Arch `pkgrel`). Defaults to `"1"`. Artifacts are named `<name>-<version>-<pkgrel>-<arch>.feather`. Per-arch overrides live in `[build.sources.<arch>].pkgrel`. |
| `description` | string | existing | One-line human description. |
| `provides` | array of string | existing | **Legacy** shorthand. Equivalent to declaring each entry in a top-level `[provides]` table with version `"*"`. Kept for back-compat (`base/bash` uses `provides = ["sh"]`). New ports should prefer the table form. |
| `depends` | array of string | existing | Runtime dependencies on other ports. Resolved by the Peacock CLI / feather at install time. |
| `libc` | string | **new (optional)** | Target C library for a PeacockOS base package: `"glibc"` (default) or `"musl"`. Selects the compiler family resolved from `toolchains.toml`; it does not select a rootfs, repo, or channel. |
| `flavor` | array of string | **deprecated for builds** | Legacy build-flavor filter (`"arch"`, `"debian"`, `"alpine"`). Not used by the PeacockOS base build path; retained for guest/compat metadata and back-compat. New base ports must use `libc`. |
| `runtime` | string | **new (optional)** | Where the package _runs_ at runtime: `"peacock"`, `"compat-glibc"`, `"compat-debian"`, `"compat-android-atl"`. Absent ⇒ runs against the Peacock base layer with no compat shim. This is independent of `[build]`, which describes where it is _built_. |

### `libc` examples

```toml
libc = "glibc"    # native toolchain, dynamic userland, desktop (default)
libc = "musl"     # musl-cross-<arch>; static recovery/initramfs tools
# libc key absent  # same as "glibc"
```

`libc` selects `$CC`/`CROSS_COMPILE` through `toolchains.toml`:

```toml
[libc.glibc.native.c-toolchain]
packages = ["gcc"]

[libc.musl.native.c-toolchain]
packages = ["musl-cross-{arch}"]
```

Both variants are normal packages in the same per-arch repository. A static
tool is an ordinary musl package; static linking is a port/build-system
concern, not a separate manifest field. There is no `link`, `kind`, `stage`,
or `profile` key.

### `runtime` examples

```toml
runtime = "peacock"             # native peacock-platform package, no libc shim
runtime = "compat-glibc"        # links against glibc; on musl flavors, launched under /compat/glibc
runtime = "compat-debian"       # full debian rootfs userspace under /compat/debian
runtime = "compat-android-atl"  # binary runs through the Android Translation Layer
```

---

## `[install]` — NEW

Describes where the staged tree lands on the installed system. `package()`
populates `$pkgdir`, a stage tree that mirrors the install root; `[install]`
tells feather which root that tree belongs to in the Peacock base layer.

| Key | Type | Required | Meaning |
|---|---|---|---|
| `layout` | string | yes (for new ports; legacy ports defaulted to `"system"` by the Phase 1 pass) | One of `"system"`, `"app"`, `"compat"`, `"meta"`. |
| `prefix` | string | no | Install root. Default depends on `layout` (see below). |
| `files` | array of string | no | Explicit list of installed paths, relative to `prefix`. If absent, the full stage tree is installed. |

### `layout` values

| `layout` | Default `prefix` | Owner | Notes |
|---|---|---|---|
| `"system"` | `/` | feather — Peacock base layer | The stage tree is a full root tree (`usr/`, `etc/`, `boot/`, ...), overlaid directly at `/` (or `<root>/` with `ftr --root`). Most base/device ports use this, including platform packages that used to live under `/peacock`. |
| `"app"` | `/apps/<name>` | feather | Per-app overlay prefix. `<name>` is `[package].name`. App carries its own `bin/`, `lib/`, `share/`, `manifest.toml`. |
| `"compat"` | `/compat/<runtime>` | feather | Compat-runtime rootfs contents (glibc, debian, atl, ...). `<runtime>` is the value of `[package].runtime` minus the `compat-` prefix. |
| `"meta"` | none | feather | Metapackage: no `files/` tree; only `depends` and hooks. Used by `peacock-base`, `init-*`, and `flavor-*`. |

### Worked examples

**`layout = "system"`** — most file-bearing ports after the Phase 1 migration:

```toml
[package]
name = "bash"
version = "5.3.9.1"
description = "The GNU Bourne Again shell (Arch version)"
provides = ["sh"]

[install]
layout = "system"
# prefix defaults to "/" (the stage is a full root tree)

[build]
# ... unchanged
```

**`layout = "app"`** — a third-party app:

```toml
[package]
name = "com.example.notes"
version = "1.2.3"
description = "Notes app for Peacock"
runtime = "compat-glibc"

[install]
layout = "app"
# prefix defaults to "/apps/com.example.notes"
# files defaults to full stage tree
```

**`layout = "compat"`** — a glibc rootfs slice shipped for musl-base flavors:

```toml
[package]
name = "compat-glibc-runtime"
version = "2.39"
description = "glibc rootfs for /compat/glibc"
libc = "glibc"                 # the build environment, not the guest flavor
flavor = ["alpine"]            # guest metadata only (retired build axis)
runtime = "compat-glibc"

[install]
layout = "compat"
# prefix defaults to "/compat/glibc"
```

**`layout = "meta"`** — the Peacock base metapackage:

```toml
[package]
name = "peacock-base"
version = "0.1.3"
description = "PeacockOS base metapackage — compatibility entry point for peacock-runtime."
depends = ["peacock-runtime"]

[install]
layout = "meta"          # no files/ tree; depends + hooks only

[build]
type = "raw"
```

The package-set metapackages use the same shape: `peacock-runtime` (base
runtime) and `peacock-live` (x86_64 live desktop set). There is no build
metapackage: the shared build rootfs is the artifact named `peacock-build`, and
its `package_set` lists actual packages. `flavor-arch` / `flavor-alpine` /
`flavor-debian` and `init-openrc` / `init-systemd` also pull a dependency set
rather than shipping files.

---

## `[build]`

How to obtain and build the sources.

| Key | Type | Status | Meaning |
|---|---|---|---|
| `source` | string | existing | Upstream tarball / git URL. |
| `checksum` | string | existing | Expected checksum of the source (may be empty during dev). |
| `sources` | table | **new (optional)** | Per-arch source overrides, keyed by target arch (`aarch64`, `x86_64`, `armv7`). See below. |
| `build_deps` | array of string | existing | Build-time **PeacockOS package names**, installed by ftr from the normal repo into the sandbox overlay immediately before the build. There is no per-flavor alias table. Every tool the build invokes must be listed (autotools ports declare `gcc`, `make`, and `gawk`; make-only ports declare `gcc` and `make`; patch users declare `patch`; diff/cmp users declare `diffutils`; Perl users declare `perl`); only a capability-resolved toolchain such as `c-toolchain` is implicit. The shared `peacock-build` rootfs supplies ftr, glibc, and POSIX basics, not compilers. |
| `build_dep_packages` | array of string | existing | Local PeacockOS ports that must be built first and installed into the sandbox overlay. Kept distinct from `build_deps` only for build ordering. |
| `dependencies` | array of string | existing | Device/runtime packages the legacy image path walks. These are **not** installed into the build rootfs. |
| `dependencies_openrc` | array of string | existing | Runtime dependencies that only apply when the target init system is OpenRC. |
| `dependencies_systemd` | array of string | existing | Runtime dependencies that only apply when the target init system is systemd. |
| `type` | string | current | Build-phase set sourced from `lib/build/<type>.sh`: `autotools` \| `make` \| `kernel` \| `bootloader` \| `cross` \| `raw` (default). Drives prepare→build→check→package; a sibling `build.sh` overrides any phase. `cross` is the shared binutils+GCC (+musl sysroot) driver used by `cross-gcc-*` and `musl-cross-*`. The retired `binary` type is not allowed for PeacockOS base packages. |
| `script` | string (multi-line) | **deprecated** | Legacy inline build script that populated `stage/`. Removed from every port; retained only in the parser for back-compat. New ports MUST use `type` + `build.sh` — CI rejects new inline `script`. |
| `use_qemu` | bool or `"auto"` | existing | Whether the build needs QEMU user emulation (for cross-builds). |
| `cross_compile` | string | existing | Cross-compile triplet prefix, e.g. `"aarch64-linux-gnu-"`. Empty = host build. |

### Build model: `type` + `build.sh` (replaces inline `script`)

Build logic lives in a `build.sh` next to `package.toml`, not in TOML. The
harness sources `lib/build/default.sh`, then `lib/build/<type>.sh`, then the
port's `build.sh`, and runs `prepare → build → check → package`. Contract:

- `prepare()` extracts the first source tarball (`--strip-components=1`) and applies `$patches`.
- `build()` compiles; `package()` populates `$pkgdir` (the install tree — the old `stage/`).
- Env: `$srcdir $builddir $pkgdir $jobs`, plus `ARCH`/`CROSS_COMPILE` when cross. Helpers: `peacock_msg`, `peacock_die`, `peacock_extract`.
- Each type exposes overridable `default_*` steps (`default_configure` / `default_compile` / `default_install`, …) so a port overrides one step and reuses the rest — e.g. `package() { default_install; ln -sf foo "$pkgdir/usr/bin/bar"; }`.
- A kernel port that sets `prp_kernel_config` additionally stages a PRP-trimmed kernel into `stage-prp/`, which the harness packages as the `<name>-prp` subpackage. Build and stage the OS kernel first, then reconfigure the same tree for the PRP pass; do not `make clean` between passes (see `docs/adding-a-device.md`).

A vanilla port needs only `type = "autotools"` (no `build.sh`). See `lib/build/*.sh`
and `base/bash`, `base/bc`, `device/minkernel-oppo-a16` for examples.

### Per-arch sources

`[build.sources.<arch>]` overrides `[build].source` / `[build].checksum` for a
specific target arch. A missing arch falls back to the single source pair, so
existing ports are unaffected.

```toml
[build]
type = "autotools"
source = "https://ftp.gnu.org/gnu/make/make-4.4.1.tar.gz"
checksum = ""

[build.sources.aarch64]
url = "https://example.test/make-4.4.1-aarch64.tar.gz"
sha256 = "…"
pkgrel = "2"   # optional per-arch release override
```

### Distro binary repacks are retired

`type = "binary"` (downloading and repacking a pinned Arch/ALARM/Debian/Alpine
package) is not a PeacockOS base build type. Base build dependencies are normal
source ports built with the libc-selected toolchain and published to the one
per-arch `peacock` repository. There is no separate dependency channel or
recipe tree in the build model. The parser may still recognise the old type for historical
artifacts, but `tools/phase1-verify.py` rejects it for `base/` ports.

---

## `[provides]` — NEW

Capability slots this port satisfies, as a table of `name = "version"` pairs.
Use this for declaring virtual capabilities other ports can depend on (e.g.
`peacock-shell = "0.1"` so apps can require any peacock-shell ≥ 0.1).

```toml
[provides]
peacock-shell = "0.1"
qt-platform-wayland = "6"
```

The legacy `[package].provides = ["sh"]` array form is equivalent to
`[provides]\n sh = "*"` and is kept working.

`[provides]` alone does not create an install conflict: several packages may
provide the same capability, and ftr picks the highest-version provider when a
dependency names the capability instead of a package. An exact package name
always wins over providers, so a metapackage can pin a default provider.

### Kernel and UAPI header virtuals

Every kernel port advertises the kernel capability slots at its own version:

```toml
# device/linux-xiaomi-daisy/package.toml
[provides]
linux = "6.16.3"
linux-prp = "6.16.3"
linux-headers = "6.16.3"
```

Kernel packages install a kernel, modules, and boot files; they do **not**
install UAPI headers. Headers are separate, versioned packages generated from
the matching kernel source with `make headers_install`:

```toml
# base/linux-headers-6.16.3/package.toml
[provides]
linux-headers = "6.16.3"
```

The exact-name `linux-headers` package is the pin for the shared build rootfs:

```toml
# base/linux-headers/package.toml
[package]
name = "linux-headers"
version = "6.16.3"
depends = ["linux-headers-6.16.3"]

[install]
layout = "meta"

[provides]
linux-headers = "6.16.3"
```

Rules for header consumers:

- Depend on the **versioned** package (`linux-headers-6.16.3`) when the
  compiled UAPI must match a specific kernel. The version is the UAPI
  contract; the kernel package's `.rN` build revision is not part of it.
- Depend on the exact name `linux-headers` only when any compatible current
  UAPI works. ftr resolves the exact name first, so it installs the alias and
  the pinned version rather than an arbitrary kernel provider.
- Never rely on the virtual alone to select a version. `[provides]` records a
  capability; it is not a version pin.

Header packages are built per repository architecture: `ARCH` comes from the
package target, so the `asm/` headers match the repo (arm64, arm, or x86).
Versioned headers currently exist for mainline daisy (`6.16.3`) and ginkgo
(`7.2.rc2`). Downstream `linux-headers-4.19.127` and
`linux-headers-3.4.113.8` are added only when those kernels become
first-class build targets.

---

## `[conflicts]` — NEW

Ports that cannot be installed alongside this one. Same shape as `[provides]`:
`name = "constraint"`. A constraint of `"*"` means any version.

```toml
[conflicts]
peacock-shell-legacy = "*"
sddm-theme-other = ">=2.0"
```

---

## `[native]` — native package metadata (optional)

`peacock build-native` turns a port into a package for a target flavor's own
package manager. It reuses the port's `[build]` + `build.sh` to populate the
stage tree, then generates that distro's recipe and runs its packager inside a
rootfs made from the flavor's pinned install blueprint. The resulting package
is installed, upgraded, and removed by the flavor's package manager; it is not
a `.feather`.

Everything in this table is optional. Name, version, description, and the
dependency lists come from `[package]` and `[build]` when unset.

```toml
[native]
license = "MIT"                 # default: "custom"
url = "https://example.org/foo" # default: "https://peacockos.org"
arch = ["noarch"]               # any|noarch|all = arch-independent
depends = ["bar>=2"]            # override the derived runtime deps
makedepends = ["pkgconf"]       # add native build deps
provides = ["foo=1.2"]
conflicts = ["foo-legacy"]
replaces = ["foo-legacy"]
```

| Key | Type | Meaning |
|---|---|---|
| `license` | string | Distro license identifier. Defaults to `"custom"`. |
| `url` | string | Package homepage. Defaults to `https://peacockos.org`. |
| `arch` | array of string | Only the `any`/`noarch`/`all` marker is interpreted; otherwise the package uses the target arch. |
| `depends` | array of string | Replaces the derived runtime dependency list entirely. |
| `makedepends` | array of string | Added to `[build].build_deps` for native builds. |
| `provides`, `conflicts`, `replaces` | array of string | Passed through to the native package metadata. |

Runtime dependencies are derived from `[package].depends`,
`[build].dependencies`, and the flavor-init-specific list
(`dependencies_systemd` or `dependencies_openrc`) when `[native].depends` is
absent. They are written in the canonical Arch-shaped form (`name>=version`)
and then:

1. rewritten through the `[native]` table in
   `flavors/<flavor>/aliases.toml`, and
2. formatted for the target package format (`name (>= version)` for Debian,
   `name >= version` for RPM, `name>=version` for Arch/Alpine/Void).

Build dependencies follow the same path through the `[aliases]` table.
`[build].build_deps` entries that name `base-devel` expand to the flavor's
equivalent (`base-devel`, `build-base`, `build-essential`, or a gcc/make set).

### Per-flavor version constraints

A port can require specific package versions from the flavor it is built
against. Constraints run inside the native root after build dependencies are
installed (so the package manager's repository metadata is current) and before
the port's build phases. A package that is missing, or whose installed or
repository version does not satisfy the requirement, fails the build.

```toml
[native.constraints."*"]        # every flavor
glibc = ">=2.34"

[native.constraints.void]       # void only; overrides the wildcard per package
gnome-shell = ">=48,<49"
```

Each value is a comma-separated list of comparisons, all of which must hold:
`=`, `==`, `!=`, `<`, `<=`, `>`, `>=`, or a bare version (equality). Package
names are the flavor's native package names. Versions are compared with
rpm-style segment ordering, which also covers xbps, Debian, and Alpine
version strings (`48.7_1`, `1:2.3-4`, `1.0~rc1`). An exact version such as
`"48.7_1"` is a strict pin; a range lets point releases through.

This is the guardrail for schema/ABI coupling that the package manager cannot
express. For example, Phosh 0.59 is patched for GNOME 48's keybinding schema,
so its port declares `gnome-shell = ">=48,<49"` for Void; when Void moves to
GNOME 49 the build stops and asks for the patch to be re-checked rather than
silently shipping an untested combination.

### Flavor layout contract

`build.sh` runs inside the target root with these variables exported, so one
port can place files according to each distro's conventions:

```
FLAVOR                    arch|debian|alpine|kali|opensuse|fedora|void
FLAVOR_ARCH               Peacock arch (aarch64, armv7h, x86_64)
FLAVOR_NATIVE_ARCH        package-format arch (arm64, armv7hl, ...)
FLAVOR_PREFIX             /usr
FLAVOR_BINDIR             /usr/bin
FLAVOR_SBINDIR            /usr/sbin
FLAVOR_LIBDIR             /usr/lib, /usr/lib64, or /usr/lib/<multiarch>
FLAVOR_LIBEXECDIR         /usr/libexec
FLAVOR_INCLUDEDIR         /usr/include
FLAVOR_DATADIR            /usr/share
FLAVOR_SYSCONFDIR         /etc
FLAVOR_LOCALSTATEDIR      /var
FLAVOR_RUNSTATEDIR        /run
FLAVOR_SYSTEMD_UNITDIR    /usr/lib/systemd/system or /lib/systemd/system
FLAVOR_INITDIR            /etc/init.d (SysV/OpenRC)
FLAVOR_SERVICEDIR         /etc/sv (Void runit)
FLAVOR_INIT               systemd|openrc|runit
```

`PEACOCK_FLAVOR`, `PEACOCK_PACKAGER`, `PEACOCK_PACKAGE_MANAGER`,
`PEACOCK_TARGET_ARCH`, and `PEACOCK_LIBC` are also exported. Ports that write
directly to `$pkgdir` keep working; new ports should use the `FLAVOR_*` paths
for anything the distro may relocate.

### Supported flavors and packagers

| Flavor | Packager | Artifact |
|---|---|---|
| `arch` | `makepkg` (as `build`, fakeroot) | `.pkg.tar.zst` |
| `alpine` | `abuild` (as `build`, fakeroot) | `.apk` |
| `debian`, `kali` | `dpkg-deb --root-owner-group` | `.deb` |
| `opensuse`, `fedora` | `rpmbuild` | `.rpm` |
| `void` | `xbps-create` | `.xbps` |

The rootfs defaults to the `[archive]` URL + sha256 in
`blueprints/<flavor>/install.toml`, so the build matches the userland the
device installer uses. For `arch`, `debian`, and `alpine`, Peacock can fall
back to its own distro bootstrap; other flavors require a blueprint archive or
an explicit `--rootfs-url`/`--rootfs`.

Local `build-native` runs are for development and verification. Production
packages are still built and signed by each distro's own CI; genmirror stores
and serves the resulting per-flavor repositories. It does not build them.

### Historical note

The old `native/` spec tree, `flavors/<flavor>/native-packages.toml`
selection, and `tools/build-native-*.sh` producers were removed on
2026-12-02. `peacock build-native` replaces them with a single manifest-driven
producer; there is no per-package native spec tree.

---

## Parser expectations

- Repo lint: Python `tomllib` (3.11+) via `tools/phase1-verify.py`. The Go CLI
  parses with a Go TOML library and feather vendors its own C TOML parser, so
  this script is a schema check, not the only parser. Every manifest under
  `base/`, `device/`, and `compat/` parses cleanly, and `[package].libc` is
  either absent (glibc default) or `"glibc"`/`"musl"`; see
  `tools/phase1-verify.py`.
- The same lint validates `toolchains.toml`: it must be libc-keyed
  (`[triples.<libc>]` + `[libc.<libc>.<mode>.<capability>]`), carry glibc and
  musl triples for `aarch64`, `armv7h`, and `x86_64`, and name only PeacockOS
  packages. Retired `[capabilities]`, `[debarch]`, `{debarch}`, and distro
  meta-package names are rejected.
- Unknown keys in any table must not cause a hard error — Phase 2+ may
  introduce additional optional keys.
- Order of tables in the file is not significant. The Phase 1 migration
  inserts `[install]` immediately after `[package]` as a convention, but
  parsers must not rely on it.

---

## Repository tree conventions

The `peacock-ports/` tree is organised by where a port lives at install time,
not by language or upstream provenance:

| Top-level dir | Purpose | Typical `[install].layout` |
|---|---|---|
| `base/` | PeacockOS base-layer packages plus package-set metapackages (`peacock-runtime`, `peacock-live`). | `system`, `meta` |
| `device/` | Device-specific ports (bootloaders, vendor fixups, kernel forks). | `system` (mostly) |
| `compat/` | Per-runtime compat shim trees that land under `/compat/<runtime>/`. Sibling of `base/` and `device/`. | `compat` |

`blueprints/` holds the per-flavor install/OOBE TOML + scripts (see
`blueprints/SCHEMA.md`); `flavors/` holds each guest flavor's dependency
metadata. Guest flavor files are not part of the base build environment. None
of these contains `package.toml` manifests. The former `native/` spec tree was
removed with the native L2 package lane on 2026-12-02.

There is no separate dependency recipe tree in the build model: build
dependencies are normal source ports in `base/`, `device/`, or `compat/`,
published to the same per-arch `peacock` repository as everything else.

### `compat/<runtime>/` convention

- Each immediate subdirectory of `compat/` is named after the runtime it
  vendors — for example `compat/glibc/`, and (planned) `compat/debian/`,
  `compat/atl/`, `compat/peacock-v1/`.
- Ports under `compat/` **must** set both:
  - `[install].layout = "compat"`
  - `[package].runtime = "<name>"` matching the directory name.
- `[install].prefix` defaults to `/compat/<runtime>` and should be set
  explicitly for clarity (see the first example below).
- `[package].libc` selects the build environment (`glibc` or `musl`); a glibc
  compat shim is normally `libc = "glibc"`.
- `[package].flavor` is guest metadata: it lists which guest flavors need the
  shim. A glibc shim, for instance, only makes sense for musl-based guest
  flavors (`alpine`); on glibc-native ones (`arch`, `debian`) the shim is a
  redundant no-op. It no longer selects the build environment.

### First example

`compat/glibc/package.toml` is the canonical reference for compat-layout
ports. It ships the glibc 2.40 runtime tree so that musl-base flavors
(Alpine, postmarketOS-musl-Arch) can run glibc-only binaries (Steam, Discord,
proprietary IDEs) via `/compat/glibc/`.

See also the `[notes]` table in that manifest for the cross-compile caveats —
this is a build skeleton; Phase 8+ will add a binary-cache prebuilt path so
on-device musl hosts do not have to cross-compile glibc.

---

## Worked examples

The short `[install]`-table snippets earlier in this document show the
syntax in isolation. The subsections below point at full real (or, for
`layout = "app"`, hypothetical) `package.toml` files so the `[install]` +
`[package]` + `[build]` triple is visible together.

### Worked example: `layout = "system"`

Most base/device ports use `layout = "system"`. The canonical short example is
[`base/bash/package.toml`](./base/bash/package.toml):

```toml
[package]
name = "bash"
version = "5.3.9.1"
description = "The GNU Bourne Again shell (Arch version)"
provides = ["sh"]

# Phase 1 schema migration — defaults to layout = "system"; revisit per-port later.
[install]
layout = "system"

[build]
source = "https://ftp.gnu.org/gnu/bash/bash-5.3.tar.gz"
checksum = ""
type = "autotools"
build_deps = ["gcc", "make", "bison", "ncurses", "gawk", "grep", "sed"]
# ./build.sh overrides package() to add the /usr/bin/sh symlink.
```

Things to notice:

- `[install].prefix` is omitted; for `layout = "system"` the install root is
  `/`, so the stage tree is a full root tree (`$pkgdir/usr/...`,
  `$pkgdir/etc/...`, ...) and feather overlays it at `/`.
- `type = "autotools"` drives `configure → make → make install` with
  `--prefix=/usr` and `DESTDIR=$pkgdir`, matching the `/usr` configure prefix.
  The port's `build.sh` overrides only `package()` to add `/usr/bin/sh`.
- The legacy `[package].provides = ["sh"]` array shorthand is preserved —
  equivalent to a top-level `[provides]\n sh = "*"`.

### Worked example: `layout = "app"`

> **No `app/` ports have landed in the ports tree yet.** This subsection is
> a hypothetical manifest showing the canonical shape Phase 5 apps will
> use. See the Phase 5 entry in `Peacock/BACKLOG.md` for the open work
> blocking the first real app port.

A speculative `app/com.example.notes/package.toml`:

```toml
[package]
name = "com.example.notes"
version = "1.2.3"
description = "Notes app for Peacock OS"
runtime = "compat-glibc"            # links against glibc; uses /compat/glibc
                                    # on musl-base flavors transparently

[install]
layout = "app"
# prefix defaults to "/apps/com.example.notes"
# files defaults to the full stage tree; explicit list only if you want
# to ship a subset of what the build produced
files = [
  "bin/notes",
  "lib/libnotes-core.so",
  "share/com.example.notes/",
  "manifest.toml",                  # the runtime launcher manifest, separate
                                    # from this build-time package.toml
]

[build]
source = "https://example.com/notes-1.2.3.tar.gz"
checksum = ""
type = "raw"
build_deps = ["gcc", "make", "qt6-base"]
# ./build.sh runs the cmake configure/build/install into $pkgdir.

[provides]
com.example.notes = "1.2"

[conflicts]
com.example.notes-legacy = "*"
```

Things to notice:

- The package name uses reverse-DNS — convention for `layout = "app"` so
  `/apps/<name>/` is globally unique.
- `[install].prefix` defaults to `/apps/<name>` where `<name>` is
  `[package].name`. The cmake invocation in `build.sh` bakes that prefix into
  the install layout via `DESTDIR + --prefix`.
- `runtime = "compat-glibc"` lets the app declare its libc requirement
  once; `ftr` handles namespace pivoting at launch time on musl flavors
  (this part of `ftr` does not exist yet — Phase 5 work).
- Per-app state goes to `/data/com.example.notes/`, not anywhere under
  `/apps/`. The manifest schema does not currently describe `/data/`
  policy; that schema lands with Phase 5 too.

### Worked example: `layout = "compat"`

The canonical reference is [`compat/glibc/package.toml`](./compat/glibc/package.toml).
A trimmed version showing the load-bearing pieces:

```toml
[package]
name = "compat-glibc"
version = "2.40"
description = "glibc 2.40 runtime tree for /compat/glibc/, used by musl-base flavors..."
libc = "glibc"                     # build environment
flavor = ["alpine"]                 # guest metadata: only musl-base flavors need this shim
runtime = "glibc"

# Phase 7 schema migration — first compat-layout port.
[install]
layout = "compat"
prefix = "/compat/glibc"

[build]
source = "https://ftp.gnu.org/gnu/glibc/glibc-2.40.tar.gz"
checksum = ""
type = "raw"
build_deps = ["gcc", "make", "bison", "gawk", "python"]
# ./build.sh configures --prefix=/compat/glibc, builds, and stages into $pkgdir.

[provides]
glibc = "2.40"

[notes]
status = "skeleton"
caveats = [
  "This is a build skeleton. Actual cross-compile for Alpine targets...",
  # ...
]
```

Things to notice:

- `prefix` is set explicitly to `/compat/glibc` even though the default
  `/compat/<runtime>` would resolve to the same string — the convention is
  to be explicit for `layout = "compat"` so the install path is greppable.
- `[package].runtime = "glibc"` matches the directory name `compat/glibc/`
  per the "Repository tree conventions" section above.
- `[package].libc = "glibc"` selects the native build environment;
  `[package].flavor = ["alpine"]` is guest metadata declaring the shim is only
  meaningful on musl-base guest flavors. Building it on another host still
  works but produces a harmless duplicate glibc tree.
- The non-standard `[notes]` table is preserved by the parser (round-trips
  cleanly) even though no consumer reads it yet — useful for parking
  caveats on the port for future readers.
