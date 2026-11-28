# Native L2 packages

Packages built for the **flavor's own package manager**, not feather. The
flavor's package manager installs, upgrades, and removes them; feather stays
responsible for the L1 base and for additive overlay files.

This is Lane 1 of the L2 plan (`STALE-READMES.md` §B).

## Published layout

```
https://genmirror.peacockos.org/native/<flavor>/<arch>/<channel>/
```

Examples:

```
native/arch/aarch64/stable/       pacman repo: peacock.db.tar.zst + *.pkg.tar.zst
native/arch/x86_64/stable/
native/artix/x86_64/stable/       pacman repo: peacock.db.tar.zst + *.pkg.tar.zst
native/alpine/aarch64/stable/     apk repo:    APKINDEX.tar.gz + *.apk
native/debian/arm64/stable/       apt repo:    Packages.gz + *.deb
native/fedora/aarch64/stable/     dnf repo:    repodata/ + *.rpm
native/void/aarch64/stable/       xbps repo:   index + *.xbps
```

Artix is the OpenRC/pacman target; its official repos are x86_64-only.

`flavors/` is **not** reused for this. It already holds the distro rootfs
tarballs at `flavors/<channel>/<arch>/<flavor>-base.tar.xz`, pinned by the
flavor blueprints. Keeping native repos under `native/` avoids a
`flavors/<flavor>` vs `flavors/<channel>` ambiguity and leaves the published
rootfs URLs unchanged.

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

`version` and `description` come from the port's `package.toml`; they are not
duplicated here.

## Build

```sh
./tools/build-native-arch.sh \
  --spec native/arch/peacock-sddm-theme-peacock-phone.toml \
  --chroot "$HOME/.local/var/peacock/build-chroot/aarch64" \
  --out out/native/arch/aarch64
```

The producer generates a PKGBUILD that sources the port's `build.sh`, runs
`makepkg` as a non-root user inside the L2 chroot, and copies the resulting
`.pkg.tar.zst` to `--out`. Pass `--sign-key <gpg-key>` to also emit
`<pkg>.sig`; pass `--repo <dir>` to run `repo-add` and maintain
`peacock.db.tar.zst`.

The same producer works for Artix: use an x86_64 Artix chroot and a
`native/artix/...` spec. Artix's official repos are x86_64-only, so its
native repo is `native/artix/x86_64/<channel>/`.

Current limits: only source-less ports (`type = "raw"`, no
`[build].source`) are supported, because the producer copies only `build.sh`.
A port with patches or auxiliary files needs those added to the staging
step first. `makedepends` from the spec are installed into the chroot before
`makepkg` runs. `out/` is gitignored.

## Publish

Upload the repo directory to
`genmirror.peacockos.org/native/<flavor>/<arch>/<channel>/`. Keep the DB,
its `.sig`, and the packages in one rsync pass so a client never sees a DB
that references a package or signature that has not landed yet. Exclude
`*.old` (repo-add backups). `repo-add` replaces an entry for the same
version but keeps older versions; prune them in the publish step if the
channel should not retain rollback artifacts.

## Status

- [x] Arch PoC: `peacock-sddm-theme-peacock-phone` built and installed from a
      pacman repo into a throwaway root.
- [ ] Native display-fix packages. Assumption for now: OpenRC, targeting
      Artix (x86_64, pacman) and Alpine (aarch64, apk). The existing OpenRC
      base ports are Artix-derived. Arch itself stays limited to
      init-agnostic assets. The existing device glue is not a mechanical
      repack — it replaces distro-owned init files and writes some config at
      runtime. Scope and conflicts are recorded in `STALE-READMES.md` §B
      Lane 1; implementation is deferred.
- [ ] Debian/RPM/apk/xbps producers.
- [ ] CI matrix (flavor × arch).
