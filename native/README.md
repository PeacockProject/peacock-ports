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
https://genmirror.peacockos.org/native/<flavor>/<arch>/<channel>/
```

Examples:

```
native/arch/aarch64/stable/       pacman repo: peacock.db.tar.zst + *.pkg.tar.zst
native/arch/x86_64/stable/
native/alpine/aarch64/stable/           apk channel root (client URL)
native/alpine/aarch64/stable/aarch64/   apk payload: APKINDEX.tar.gz + *.apk
native/debian/arm64/stable/       apt repo:    Packages.gz + *.deb
native/fedora/aarch64/stable/     dnf repo:    repodata/ + *.rpm
native/void/aarch64/stable/       xbps repo:   index + *.xbps
```

`flavors/` is **not** reused for this. It already holds the distro rootfs
tarballs at `flavors/<channel>/<arch>/<flavor>-base.tar.xz`, pinned by the
flavor blueprints. Keeping native repos under `native/` avoids a
`flavors/<flavor>` vs `flavors/<channel>` ambiguity and leaves the published
rootfs URLs unchanged.

apk always appends `/<arch>/` to a repository URL, so an Alpine channel root
needs an `<arch>/` payload directory (or an equivalent server redirect). The
client URL is the channel root; for example,
`https://genmirror.peacockos.org/native/alpine/aarch64/stable` resolves its
index at `.../stable/aarch64/APKINDEX.tar.gz`. The other formats keep their
metadata under the channel root.

## Package naming

- Every package starts with `peacock-`.
- Dependencies are the flavor's native package names (`sddm`, `openrc`,
  `xf86-input-libinput`, ...), never feather names.
- A native package may depend on another native Peacock package
  (`peacock-sddm-theme-peacock-phone`).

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
  --out out/native/arch/aarch64
```

Alpine:

```sh
./tools/build-native-alpine.sh \
  --spec native/alpine/peacock-sddm-theme-peacock-phone.toml \
  --chroot "$HOME/.local/var/peacock/build-chroot/alpine/aarch64" \
  --out out/native/alpine/aarch64 \
  --sign-key /path/to/ci-signing-key.rsa \
  --repo out/native/alpine/aarch64/stable/aarch64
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
  installed into the chroot and copied into the repo.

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
`genmirror.peacockos.org/native/<flavor>/<arch>/<channel>/`; genmirror only
stores and serves it. For Alpine, the repo directory is the channel's
`<arch>/` payload directory, not the channel root. Keep the index
(`peacock.db.tar.zst` or `APKINDEX.tar.gz`), its signature, and the packages
in one rsync pass so a client never sees an index that references a package
or signature that has not landed yet. Exclude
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
- [ ] Native display-fix packages. Assumption for now: OpenRC, with Alpine as
      the first OpenRC target; Arch stays limited to init-agnostic assets.
      The existing device glue is not a mechanical repack — it replaces
      distro-owned init files and writes some config at runtime. Scope and
      conflicts are recorded in `STALE-READMES.md` §B Lane 1; implementation
      is deferred.
- [ ] Debian/RPM/xbps producers.
- [ ] Distro CI matrix (flavor × arch) that builds and signs each format;
      genmirror only hosts the signed repos.
