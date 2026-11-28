# Native L2 packages

Packages built for the **flavor's own package manager**, not feather. The
flavor's package manager installs, upgrades, and removes them; feather stays
responsible for the L1 base and for additive overlay files.

This is Lane 1 of the L2 plan (`STALE-READMES.md` §B).

Production packages are built and signed by each distro's CI using that
format's producer. genmirror only stores and serves the resulting per-distro
folders; it does not build or sign packages. Running a producer locally is for
PoC and verification.

## Published layout

```
https://genmirror.peacockos.org/native/<flavor>/<channel>/<arch>/
```

Examples:

```
native/arch/stable/aarch64/          pacman repo: peacock.db.tar.zst + *.pkg.tar.zst
native/arch/stable/x86_64/
native/alpine/stable/                apk channel root (client URL)
native/alpine/stable/aarch64/        apk payload: APKINDEX.tar.gz + *.apk
native/debian/stable/arm64/          apt repo:    Packages.gz + *.deb
native/fedora/stable/aarch64/        dnf repo:    repodata/ + *.rpm
native/void/stable/aarch64/          xbps repo:   index + *.xbps
```

`flavors/` is **not** reused for this. It already holds the distro rootfs
tarballs at `flavors/<channel>/<arch>/<flavor>-base.tar.xz`, pinned by the
flavor blueprints. Keeping native repos under `native/` avoids a
`flavors/<flavor>` vs `flavors/<channel>` ambiguity and leaves the published
rootfs URLs unchanged.

Every channel is split by architecture, so the directory layout is the same
for every format and matches the `flavors/<channel>/<arch>/` ordering. apk is
the one client that appends `/<arch>/` itself: the Alpine client URL is the
channel root, for example
`https://genmirror.peacockos.org/native/alpine/stable`, and apk resolves its
index at `.../stable/aarch64/APKINDEX.tar.gz`. The other formats point at the
arch directory directly (`.../<channel>/<arch>/`) or use their own `$arch`
substitution.

## Package naming

- Every package starts with `peacock-`.
- Dependencies are the flavor's native package names (`sddm`, `openrc`,
  `xf86-input-libinput`, ...), never feather names.
- A native package may depend on another native Peacock package
  (`peacock-sddm-theme-peacock-phone`).

## Dependency maps

A native spec's `depends` is resolved through the flavor's
`flavors/<flavor>/aliases.toml` `[native]` table before the PKGBUILD or
APKBUILD is written:

- A canonical port name (the Arch-shaped names used by
  `[build].dependencies_openrc`) is rewritten to the flavor's package name.
  For example, Alpine maps `xorg-xinput` to `xinput` and `udev-openrc` to
  `eudev-openrc`.
- A whitespace-separated value expands to multiple packages.
- An empty value drops the dependency: the flavor has no equivalent, or
  another dependency already provides it.
- A name with no entry passes through unchanged, so a spec may also list the
  flavor's native names directly.

The map is per distro, not per package. Add a name once in
`flavors/<flavor>/aliases.toml` and every spec built for that flavor can use
the canonical name. This is separate from the file's `[aliases]` table, which
rewrites build-time dependencies for the build chroot.

## Selecting packages per flavor

Each flavor declares the native packages its rootfs should get in
`flavors/<flavor>/native-packages.toml`:

```toml
[packages]
base = []
desktop = ["peacock-sddm-theme-peacock-phone"]
```

- `base` is installed by the install blueprint after the flavor rootfs is
  extracted. Keep it safe for a console-only system: it must not pull a
  display manager or desktop stack.
- `desktop` is installed by the first-boot configure blueprint only when a
  desktop/login manager is selected. The SDDM theme lives here because it
  depends on `sddm`, which pulls Qt/X. The Alpine `base` group is
  deliberately empty today.

This file is only a selection. It does not build, sign, or publish anything.
Every name must start with `peacock-` and have a matching
`native/<flavor>/<name>.toml` spec; `tools/native_packages.py --check`
verifies that link. The selection is separate from the `[native]` dependency
map above: the selection says *which* Peacock packages to install, while
`[native]` translates *their dependencies* into the flavor's package names.

## Delivery to an installed flavor

Native packages are not installed through feather. Feather owns L1; the
flavor's package manager owns everything inside `/flavors/<flavor>`. The
on-device flow is:

1. The distro CI publishes a signed repo at
   `native/<flavor>/<channel>/<arch>/`.
2. Flavor installation (`install.toml`) or first boot (`configure.toml`)
   writes the repo definition and public key into the flavor and installs the
   selected packages.
3. The flavor's package manager owns install, upgrade, and removal from then
   on.

The repo + key are declared in the blueprint's signed `[native]` table:

```toml
[native]
repo_base  = "https://genmirror.peacockos.org/native/alpine"
channel    = "stable"
key_name   = "peacock-native.rsa.pub"
key_sha256 = "…"  # SHA-256 of the published key; empty = HTTPS-only trust
```

The runner exports these as `BP_NATIVE_REPO_BASE`, `BP_NATIVE_CHANNEL`,
`BP_NATIVE_KEY_NAME`, and `BP_NATIVE_KEY_SHA256`. Because the TOML is
minisign-verified, the repo location and key digest are trusted without
shipping a second trust anchor. Private signing keys stay in the distro CI.

Alpine's stage script (`blueprints/alpine/native-packages.sh`) is wired in
twice:

- `install.toml` runs it as `native-base` after `prep-base`. It adds the
  repo + key and installs the `base` group; if the installer has no working
  `chroot`/`apk` yet, it logs a warning and leaves the work to the OOBE.
- `configure.toml` runs it as `native-desktop` after `desktop`. It re-adds
  the repo + key idempotently and installs `base` plus `desktop` when a
  desktop was selected; here `run_in_target` always works, so a failure is
  fatal.

The runner only fetches the TOML and the scripts it names, so the package
lists live in the stage script rather than in an auxiliary file.
`tests/native_blueprint_test.py` keeps them in sync with
`flavors/alpine/native-packages.toml`, and `tests/native_stage_test.sh`
exercises the install/OOBE/console paths without root.

Per distro:

| Flavor | Repo config | Key | Install | Status |
| --- | --- | --- | --- | --- |
| Alpine | `/etc/apk/repositories` | `/etc/apk/keys/` | `apk add` | implemented + deployed |
| Debian | `/etc/apt/sources.list.d/peacock.list` with `signed-by=` | `/etc/apt/keyrings/` | `apt-get update && apt-get install` | producer + stage pending |
| Arch | `[peacock]` in `/etc/pacman.conf` | pacman key trust | `pacman -Sy --needed` | producer implemented; on-device stage pending |

`tools/install-native-packages.sh` implements the same repo/key/install
mechanics for a host-side staged root (build-time verification and local
testing). It is not the on-device path, and `tools/pack-flavor-base.sh` no
longer bakes native packages into the `flavor-<name>-base` feather.

Today Alpine is the only flavor with a non-empty selection and an on-device
stage. Arch has a producer and local PoC but keeps its selection empty until
its on-device stage lands; Debian's producer and stage are still pending.

## Source of truth

The file payload stays in the port's `build.sh` (`prepare()`, optional
`build()`, and `package()`). A native spec only adds the per-flavor package
metadata, because native dependency names and init systems differ from the
feather manifest:

```toml
# native/arch/peacock-sddm-theme-peacock-phone.toml
[package]
port = "base/peacock-sddm-theme-peacock-phone"
name = "peacock-sddm-theme-peacock-phone"
pkgrel = 1
arch = ["any"]
depends = ["sddm"]
```

```toml
# native/alpine/peacock-sddm-theme-peacock-phone.toml
[package]
port = "base/peacock-sddm-theme-peacock-phone"
name = "peacock-sddm-theme-peacock-phone"
pkgrel = 1
arch = ["noarch"]
license = "CC-BY-SA-4.0"
depends = ["sddm"]
```

`version` and `description` come from the port's `package.toml`; they are not
duplicated here. Arch calls architecture-independent packages `any`; Alpine
calls them `noarch`. Alpine specs must also name a `license`.

## Build

The commands below are the same entry points each distro's CI uses. Running
them locally is for PoC and verification; production builds and signatures
belong in the distro CI, not on genmirror or a developer machine.

Arch:

```sh
./tools/build-native-arch.sh \
  --spec native/arch/peacock-sddm-theme-peacock-phone.toml \
  --chroot "$HOME/.local/var/peacock/build-chroot/aarch64" \
  --out out/native/arch \
  --repo out/native/arch/stable/aarch64
```

Alpine:

```sh
./tools/build-native-alpine.sh \
  --spec native/alpine/peacock-sddm-theme-peacock-phone.toml \
  --chroot "$HOME/.local/var/peacock/build-chroot/alpine/aarch64" \
  --out out/native/alpine \
  --sign-key /path/to/ci-signing-key.rsa \
  --key-name peacock-native.rsa.pub \
  --repo out/native/alpine/stable/aarch64
```

Each producer generates a native build file that sources the port's
`build.sh`, runs the build as an unprivileged user inside the L2 chroot, and
copies the resulting package to `--out`.

- **Arch** (`build-native-arch.sh`) runs `makepkg`, emits `.pkg.tar.zst`, and
  with `--repo <dir>` runs `repo-add` to maintain `peacock.db.tar.zst`.
  `--sign-key <gpg-key>` also emits `<pkg>.sig`.
- **Alpine** (`build-native-alpine.sh`) runs `abuild`, emits `.apk`, and with
  `--repo <dir>` rebuilds and signs `APKINDEX.tar.gz`. `--sign-key` points at
  an abuild RSA key (with `<key>.pub` beside it); the matching public key is
  installed into the chroot and copied into the repo. Pass `--key-name` with
  the filename the device installs under `/etc/apk/keys/` (for Alpine,
  `peacock-native.rsa.pub`); both the package and index signatures embed it,
  so a mismatch makes `apk` report `UNTRUSTED signature`.

In CI, `--sign-key` points at the key provisioned by that distro's CI. Private
signing keys stay in CI and are never stored on genmirror.

Alpine indexes are per-architecture. `apk` appends `/<arch>/` to the repo URL
when fetching, so the producer runs `apk index --rewrite-arch <arch>`: even a
`noarch` package is indexed as `A:aarch64`, matching Alpine's own repos. A
local test repo served as `file:///repo` therefore needs the index and `.apk`
in `repo/aarch64/`, not `repo/noarch/`.

Current limits: only source-less ports (`type = "raw"`, no
`[build].source`) are supported, because the producers copy only `build.sh`.
A port with patches or auxiliary files needs those added to the staging
step first. `makedepends` from the spec are installed into the chroot before
the build runs. `out/` is gitignored.

## Publish

Each distro's CI uploads the signed repo directory to
`genmirror.peacockos.org/native/<flavor>/<channel>/<arch>/`; genmirror only
stores and serves it. For Alpine, the repo directory is the channel's
`<arch>/` payload directory, not the channel root. Keep the index
(`peacock.db.tar.zst` or `APKINDEX.tar.gz`), its signature, the packages, and
the repo public key in one rsync pass so a client never sees an index that
references a package or signature that has not landed yet. The key filename
must match the blueprint's `key_name` (Alpine: `peacock-native.rsa.pub`); the
producer's `--key-name` makes the package and index signatures agree with it.
Exclude
`*.old` (repo-add backups). `repo-add` replaces an entry for the same version
but keeps older versions; prune them in the publish step if the channel
should not retain rollback artifacts.

## Status

- [x] Arch local PoC: `peacock-sddm-theme-peacock-phone` built and installed
      from a locally signed pacman repo into a throwaway root.
- [x] Alpine local PoC: the same theme built as `1.0.6-r1` (`noarch`) with
      `abuild`, signed with a throwaway key, indexed, and installed with
      `apk add` from a signed local repo into a throwaway Alpine 3.24 aarch64
      root.
- [x] Per-flavor selection + Alpine consumer: `flavors/alpine/native-packages.toml`
      selects the theme for `desktop`; `tools/install-native-packages.sh`
      provisioned the signed local repo and public key, installed the theme
      into the Alpine test root, and removed the temporary repository line.
      The `base` group stays empty so a console flavor does not pull SDDM/Qt.
- [x] Genmirror Alpine deployment (2026-11-29): `native/alpine/stable/aarch64/`
      serves the signed `APKINDEX.tar.gz`, the `peacock-sddm-theme` `.apk`
      (signed as `peacock-native.rsa.pub`), and that public key. Both Alpine
      blueprints pin its SHA-256; `peacock-oobe` 0.2.3 is indexed and signed
      in `stable/aarch64/`. `apk add` from the channel-root URL was verified
      with only the published key trusted.
- [x] On-device Alpine consumer (2026-11-28): the signed `install.toml` and
      `configure.toml` carry a `[native]` table (`repo_base`, `channel`,
      `key_name`, `key_sha256`); the runner exports it as `BP_NATIVE_*`, and
      `blueprints/alpine/native-packages.sh` adds the repo + key and installs
      the selection with `apk`. `native-base` runs after `prep-base` and
      defers to the OOBE when the installer has no usable chroot;
      `native-desktop` runs after `desktop` and fails hard. Package lists are
      hardcoded in the stage script and kept in sync by
      `tests/native_blueprint_test.py`; `tests/native_stage_test.sh` covers
      the install/OOBE/console paths. `key_sha256` is pinned to the deployed
      genmirror key; distro CI rotates the pin with the signing key.
- [x] Per-flavor dependency-name maps: `[native]` in
      `flavors/<flavor>/aliases.toml`, resolved by both native producers and
      the Go builder's `ResolveNativeDeps`. The builder's non-Arch
      flavor-install path is still pacman-shaped; the resolver is ready for it.
- [ ] Native display-fix packages. Assumption for now: OpenRC, with Alpine as
      the first OpenRC target; Arch stays limited to init-agnostic assets.
      The existing device glue is not a mechanical repack — it replaces
      distro-owned init files and writes some config at runtime. Scope and
      conflicts are recorded in `STALE-READMES.md` §B Lane 1; implementation
      is deferred.
- [ ] Debian/RPM/xbps producers.
- [ ] Distro CI matrix (flavor × arch) that builds and signs each format;
      genmirror only hosts the signed repos.
