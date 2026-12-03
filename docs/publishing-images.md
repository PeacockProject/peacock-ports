# Publishing device images

The live genmirror tree exposes flashable PRP recovery and MinKernel (`mk`)
images under `/edge/images/`. The same files are payloads of the signed
`prp-*` and `minkernel-*` feather packages; the publisher extracts them so a
user can download an image without installing the package.

## Layout

```
https://genmirror.peacockos.org/edge/images/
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

It reads `<live>/edge/<arch>/index.toml`, verifies each archive against the
index (sha256 and size), extracts the image from
`/usr/share/peacock/{recovery,bootloaders}/`, and publishes it with checksum,
signature, metadata, a `current` link, and a rebuilt signed index.

Useful flags:

```sh
tools/publish-images.py --dry-run          # list what would be published
tools/publish-images.py --channel edge     # package channel (default: edge)
tools/publish-images.py --arch aarch64     # limit architectures
tools/publish-images.py --live /path       # alternate genmirror root
```

Defaults: `--live` comes from `PKGD_LIVE`, `--channel` from `PKGD_CHANNEL`
(or `edge`), the signing key from `PKGD_GENMIRROR_SEC`, and the signer from
`FTR_SIGN`. The tool is idempotent
and takes an exclusive lock, so it is safe to rerun.

The pkg-worker now calls the publisher automatically after it publishes a
`prp-*` or `minkernel-*` feather package, so a normal queued image rebuild
updates both trees in one job. The tool is also safe to run by hand after a
manual package publication; it is idempotent and takes an exclusive lock.

## Build tooling

Image ports use the normal package dependency model. `build_deps` resolve in
the x86_64 build chroot; `build_dep_packages` follow the device architecture
(the kernel, busybox, splash, dropbear). Everything the image builds need is a
published package, never a host workaround:

| Package | Used for |
| --- | --- |
| `zig` | static `mkbootimg` build |
| `llvm` | MinKernel `clang`, `ld.lld`, `llvm-objcopy` |
| `mkbootimg` | assembling the boot image |
| `mkdtboimg` | wrapping the FDT in an Android `dt_table` |
| `dtc` | compiling the vendored DTS |
| `bc`, `cpio`, `kmod` | kernel build and `modules_install` |
| `libxml2`, `python` | LLVM runtime and `mkdtboimg` |

`mkdtboimg` pins AOSP libufdt `mkdtboimg.py` at commit `9b70f59` and vendors
the script in `base/mkdtboimg/`; Gitiles directory archives are generated on
demand and are not byte-reproducible. `linux-oppo-a16` embeds the OPLUS/MTK
vendor trees under `vendor/` in its pinned kernel archive, so the kernel builds
from one self-contained tarball (no separate vendor repo).

`tools/image-ci.py` checks the live x86_64 `index.toml` for these tools and
queues any missing ones, in dependency order, before dispatching the images.

## CI

`.github/workflows/images.yml` builds and publishes every supported image on
pushes that touch an image port, its device metadata, a build tool, or the
publisher. The runner only talks to pkgd; the host worker does the compilation.

One-time setup:

1. In Authentik, create an **API** token for a user in `peacock-maintainers`
   (**Directory → Tokens**, `intent = "api"`). The default `verification`
   intent is rejected by `/users/me/`.
2. Add the token to the `peacock-ports` repository as the secret
   `PKGD_TOKEN` (`gh secret set PKGD_TOKEN`).
3. Optionally set `PKGD_URL` in the workflow if the endpoint is not
   `https://genmirror.peacockos.org`.

The helper pins the pushed commit in every request:

```sh
python3 tools/image-ci.py --ref "$GITHUB_SHA"
```

It discovers `device/prp-*` and `device/minkernel-*`, reads each target
architecture from `device/<device>/device.toml`, and skips devices whose arch
has no worker rootfs/repo (`armv7` today). It then checks the live x86_64 index
for the host tools those builds need, builds any missing tools first, and
finally dispatches the image packages. Every job is polled through
`GET /_update/jobs/<uuid>`; a failed job prints its log tail and fails the
workflow.

Manual runs can restrict targets and force tool rebuilds:

```sh
# one image
gh workflow run images.yml -f targets=prp-oppo-a16

# rebuild zig first, then every image
gh workflow run images.yml -f rebuild=zig
```


## Verification

```sh
sha256sum -c prp-xiaomi-daisy-recovery.img.sha256
minisign -Vm prp-xiaomi-daisy-recovery.img -p genmirror.pub
```

The index carries the same provenance fields as the package repo
(`package`, `package_sha256`), so a published image can be traced back to the
signed `.feather` it came from.
