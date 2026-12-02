# Publishing device images

The live genmirror tree exposes flashable PRP recovery and MinKernel (`mk`)
images under `/peacock/images/`. The same files are payloads of the signed
`prp-*` and `minkernel-*` feather packages; the publisher extracts them so a
user can download an image without installing the package.

## Layout

```
https://genmirror.peacockos.org/peacock/images/
  index.toml
  index.toml.sig
  README.md
  prp/<device>/<version>/prp-<device>-recovery.img
  prp/<device>/<version>/<image>.img.sha256
  prp/<device>/<version>/<image>.img.sig
  prp/<device>/<version>/image.toml
  prp/<device>/current -> <version>
  mk/<device>/<version>/mk-<device>-boot.img
  mk/<device>/<version>/<image>.img.sha256
  mk/<device>/<version>/<image>.img.sig
  mk/<device>/<version>/image.toml
  mk/<device>/current -> <version>
```

`<device>` is the package name without the `prp-` or `minkernel-` prefix
(`prp-xiaomi-daisy` -> `xiaomi-daisy`, `minkernel-oppo-a16` -> `oppo-a16`).
`<version>` is the package version including the release (`0.0.32-1`).

Versions are immutable and old versions are kept. `current` points at the
newest published version for that device. Every image has a sha256 checksum
and a minisign signature; `index.toml` lists every published file and is
signed as `index.toml.sig`.

## Publishing

Run the publisher after new image packages are published to the normal repo:

```sh
cd peacock-ports
tools/publish-images.py
```

It reads `<live>/peacock/<arch>/index.toml`, verifies each archive against the
index (sha256 and size), extracts the image from
`/usr/share/peacock/{recovery,bootloaders}/`, and publishes it with checksum,
signature, metadata, a `current` link, and a rebuilt signed index.

Useful flags:

```sh
tools/publish-images.py --dry-run          # list what would be published
tools/publish-images.py --arch aarch64     # limit architectures
tools/publish-images.py --live /path       # alternate genmirror root
```

Defaults: `--live` comes from `PKGD_LIVE`, the signing key from
`PKGD_GENMIRROR_SEC`, and the signer from `FTR_SIGN`. The tool is idempotent
and takes an exclusive lock, so it is safe to rerun.

The pkgd worker does not call the publisher automatically. Run it after new
`prp-*` or `minkernel-*` packages are published; an empty `images/index.toml`
is valid and means no image packages have been published yet.

## Verification

```sh
sha256sum -c prp-xiaomi-daisy-recovery.img.sha256
minisign -Vm prp-xiaomi-daisy-recovery.img -p genmirror.pub
```

The index carries the same provenance fields as the package repo
(`package`, `package_sha256`), so a published image can be traced back to the
signed `.feather` it came from.
