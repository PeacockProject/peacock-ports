#!/usr/bin/env python3
"""Publish PRP and MinKernel images from the signed feather repos.

Scans ``<live>/<channel>/<arch>/index.toml`` (channel defaults to ``edge``) for
``prp-*`` and ``minkernel-*`` packages, verifies each archive against the signed
index (sha256 + size), extracts the image payload, and publishes it as::

    edge/images/<kind>/<device>/<version>/<image>.img
    edge/images/<kind>/<device>/<version>/<image>.img.sha256
    edge/images/<kind>/<device>/<version>/<image>.img.sig
    edge/images/<kind>/<device>/<version>/image.toml
    edge/images/<kind>/<device>/current -> <version>

``kind`` is ``prp`` or ``mk``; ``device`` is the package name without the
``prp-`` / ``minkernel-`` prefix. The tree also gets a signed
``images/index.toml`` listing every published file.

The tool is idempotent: existing files with the same sha256 are left alone,
and the index/current links are rebuilt from the on-disk metadata each run.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

KINDS = {
    "prp-": ("prp", "files/usr/share/peacock/recovery"),
    "minkernel-": ("mk", "files/usr/share/peacock/bootloaders"),
}
DEFAULT_LIVE = "/home/tiel/peacock/peacock-services/caddy/config/genmirror"
DEFAULT_SIGN_BIN = "/home/tiel/peacock/peacock-builder/bin/ftr-sign"
DEFAULT_SIGN_KEY = "/home/tiel/peacock/peacock-builder/keys/genmirror/genmirror.sec"
DEFAULT_PORTS_ROOT = str(Path(__file__).resolve().parents[1])
ARCHES = ("aarch64", "armv7h", "x86_64")

# Fallback manufacturer -> USB vendor IDs for the MTP hint in devices.toml.
# Ports can override with `usb_vids = [...]` in device.toml [device].
VENDOR_USB_VIDS = {
    "xiaomi": ["2717"],
    "redmi": ["2717"],
    "oppo": ["22d9"],
    "realme": ["22d9"],
    "oneplus": ["2a70"],
    "samsung": ["04e8"],
    "google": ["18d1"],
    "motorola": ["22b8"],
    "sony": ["0fce"],
    "huawei": ["12d1"],
    "honor": ["12d1"],
    "nokia": ["2e04"],
    "fairphone": ["2ae5"],
    "vivo": ["2d95"],
}


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def toml_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def version_key(version: str) -> tuple:
    parts = re.split(r"(\d+)", version)
    return tuple((0, int(p)) if p.isdigit() else (1, p) for p in parts if p)


def run(cmd: list[str]) -> None:
    subprocess.run(cmd, check=True)


def archive_members(archive: Path) -> list[str]:
    out = subprocess.run(
        ["tar", "--zstd", "-tf", str(archive)],
        check=True, capture_output=True, text=True,
    ).stdout
    return [line for line in out.splitlines() if line]


def extract_members(archive: Path, members: list[str], dest: Path) -> None:
    subprocess.run(
        [
            "tar", "--zstd", "-xf", str(archive), "-C", str(dest),
            "--no-same-owner", "--no-same-permissions", *members,
        ],
        check=True,
    )


def kind_for(name: str) -> tuple[str, str, str] | None:
    for prefix, (kind, subdir) in KINDS.items():
        if name.startswith(prefix) and len(name) > len(prefix):
            return kind, name[len(prefix):], subdir
    return None


def load_arch_indexes(
    live: Path, arches: list[str], channel: str
) -> list[tuple[str, Path, dict]]:
    result = []
    for arch in arches:
        index_path = live / channel / arch / "index.toml"
        if not index_path.is_file():
            print(f"skip {arch}: no index.toml", file=sys.stderr)
            continue
        with index_path.open("rb") as fh:
            data = tomllib.load(fh)
        result.append((arch, index_path.parent, data))
    return result


def verify_archive(archive: Path, entry: dict) -> None:
    if not archive.is_file():
        raise SystemExit(f"archive missing: {archive}")
    expected = entry.get("sha256")
    if not expected:
        raise SystemExit(f"{archive.name}: index has no sha256")
    actual = sha256_file(archive)
    if actual != expected:
        raise SystemExit(
            f"{archive.name}: sha256 mismatch (index {expected}, file {actual})"
        )
    size = entry.get("size")
    if size is not None and archive.stat().st_size != size:
        raise SystemExit(
            f"{archive.name}: size mismatch (index {size}, file {archive.stat().st_size})"
        )


def write_checksum(image: Path, sha256: str) -> None:
    path = image.with_name(image.name + ".sha256")
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(f"{sha256}  {image.name}\n")
    os.replace(tmp, path)


def sign_file(path: Path, sign_bin: Path, sign_key: Path) -> None:
    tmp = path.with_name(path.name + ".sig.tmp")
    run([str(sign_bin), str(sign_key), str(path), str(tmp)])
    os.chmod(tmp, 0o644)
    os.replace(tmp, path.with_name(path.name + ".sig"))


def write_metadata(dest_dir: Path, meta: dict) -> None:
    lines = ["schema = 1", "", "[image]"]
    for key in ("kind", "device", "version", "arch", "package", "package_sha256"):
        lines.append(f"{key} = {toml_string(meta[key])}")
    for item in meta["files"]:
        lines += [
            "",
            "[[file]]",
            f"name = {toml_string(item['name'])}",
            f"sha256 = {toml_string(item['sha256'])}",
            f"size = {item['size']}",
        ]
    path = dest_dir / "image.toml"
    tmp = dest_dir / ".image.toml.tmp"
    tmp.write_text("\n".join(lines) + "\n")
    os.replace(tmp, path)


def publish_entry(
    entry: dict,
    arch: str,
    arch_dir: Path,
    images_root: Path,
    sign_bin: Path,
    sign_key: Path,
    dry_run: bool,
) -> Path | None:
    name = entry.get("name", "")
    parsed = kind_for(name)
    if parsed is None:
        return None
    kind, device, subdir = parsed

    version = entry.get("version")
    if not version:
        raise SystemExit(f"{name}: index entry has no version")
    archive_name = entry.get("archive")
    if not archive_name:
        raise SystemExit(f"{name}: index entry has no archive")

    archive = arch_dir / archive_name
    verify_archive(archive, entry)

    prefix = subdir.rstrip("/") + "/"
    members = [
        m for m in archive_members(archive)
        if m.startswith(prefix) and m.endswith(".img") and not m.endswith("/")
    ]
    if not members:
        print(f"skip {name} {version} ({arch}): no image under {subdir}/")
        return None

    dest_dir = images_root / kind / device / version
    meta_path = dest_dir / "image.toml"
    if meta_path.is_file():
        with meta_path.open("rb") as fh:
            old = tomllib.load(fh).get("image", {})
        if old.get("arch") not in (None, arch):
            raise SystemExit(
                f"{kind}/{device}/{version} already published for {old['arch']}, "
                f"refusing to overwrite with {arch}"
            )

    print(f"{'plan' if dry_run else 'publish'} {kind}/{device}/{version} <- {archive_name}")
    if dry_run:
        for member in members:
            print(f"  {Path(member).name}")
        return dest_dir

    dest_dir.mkdir(parents=True, exist_ok=True)
    files = []
    with tempfile.TemporaryDirectory(prefix=".publish-", dir=images_root) as tmp:
        tmpdir = Path(tmp)
        extract_members(archive, members, tmpdir)
        for member in members:
            src = tmpdir / member
            filename = src.name
            sha = sha256_file(src)
            dest = dest_dir / filename
            if not dest.is_file() or sha256_file(dest) != sha:
                tmp_dest = dest_dir / f".{filename}.tmp"
                shutil.copyfile(src, tmp_dest)
                os.chmod(tmp_dest, 0o644)
                os.replace(tmp_dest, dest)
            write_checksum(dest, sha)
            sign_file(dest, sign_bin, sign_key)
            files.append({"name": filename, "sha256": sha, "size": src.stat().st_size})

    write_metadata(
        dest_dir,
        {
            "kind": kind,
            "device": device,
            "version": version,
            "arch": arch,
            "package": archive_name,
            "package_sha256": entry["sha256"],
            "files": files,
        },
    )
    return dest_dir


def collect_images(images_root: Path) -> list[dict]:
    rows = []
    for kind in ("prp", "mk"):
        kind_root = images_root / kind
        if not kind_root.is_dir():
            continue
        for meta_path in sorted(kind_root.glob("*/*/image.toml")):
            if meta_path.parent.is_symlink():
                continue
            with meta_path.open("rb") as fh:
                data = tomllib.load(fh)
            meta = data.get("image", {})
            if not meta:
                continue
            base = meta_path.parent.relative_to(images_root)
            for item in data.get("file", []):
                rows.append(
                    {
                        "kind": meta["kind"],
                        "device": meta["device"],
                        "version": meta["version"],
                        "arch": meta["arch"],
                        "file": (base / item["name"]).as_posix(),
                        "sha256": item["sha256"],
                        "size": item["size"],
                        "package": meta["package"],
                        "package_sha256": meta["package_sha256"],
                    }
                )
    rows.sort(key=lambda r: (r["kind"], r["device"], version_key(r["version"]), r["file"]))
    return rows


def update_current(images_root: Path) -> None:
    latest: dict[tuple[str, str], str] = {}
    for kind in ("prp", "mk"):
        kind_root = images_root / kind
        if not kind_root.is_dir():
            continue
        for meta_path in kind_root.glob("*/*/image.toml"):
            if meta_path.parent.is_symlink():
                continue
            with meta_path.open("rb") as fh:
                meta = tomllib.load(fh).get("image", {})
            if not meta:
                continue
            key = (meta["kind"], meta["device"])
            version = meta["version"]
            if key not in latest or version_key(version) > version_key(latest[key]):
                latest[key] = version
    for (kind, device), version in sorted(latest.items()):
        device_dir = images_root / kind / device
        current = device_dir / "current"
        tmp = device_dir / ".current.tmp"
        if tmp.exists() or tmp.is_symlink():
            tmp.unlink()
        os.symlink(version, tmp)
        os.replace(tmp, current)


def write_index(images_root: Path, sign_bin: Path, sign_key: Path, dry_run: bool) -> None:
    rows = collect_images(images_root)
    lines = ["schema = 1", ""]
    for row in rows:
        lines += [
            "[[image]]",
            f"kind = {toml_string(row['kind'])}",
            f"device = {toml_string(row['device'])}",
            f"version = {toml_string(row['version'])}",
            f"arch = {toml_string(row['arch'])}",
            f"file = {toml_string(row['file'])}",
            f"sha256 = {toml_string(row['sha256'])}",
            f"size = {row['size']}",
            f"package = {toml_string(row['package'])}",
            f"package_sha256 = {toml_string(row['package_sha256'])}",
            "",
        ]
    text = "\n".join(lines).rstrip("\n") + "\n"
    index_path = images_root / "index.toml"
    if dry_run:
        print(f"plan index.toml ({len(rows)} image(s))")
        return
    tmp = images_root / ".index.toml.tmp"
    tmp.write_text(text)
    os.replace(tmp, index_path)
    sign_file(index_path, sign_bin, sign_key)
    print(f"published index.toml ({len(rows)} image(s))")


def toml_value(value) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, list):
        return "[" + ", ".join(toml_string(str(v)) for v in value) + "]"
    if isinstance(value, int):
        return str(value)
    return toml_string(str(value))


def load_toml_file(path: Path) -> dict:
    if not path.is_file():
        return {}
    with path.open("rb") as fh:
        return tomllib.load(fh)


def collect_devices(ports_root: Path, images_root: Path) -> list[dict]:
    """Build the desktop catalog from peacock-ports device directories."""
    device_root = ports_root / "device"
    if not device_root.is_dir():
        return []
    rows = []
    for dev_toml in sorted(device_root.glob("*/device.toml")):
        port = dev_toml.parent.name
        dev_data = load_toml_file(dev_toml)
        dev = dev_data.get("device", {}) or {}
        status = load_toml_file(dev_toml.parent / "status.toml")
        status_dev = status.get("device", {}) or {}
        status_sw = status.get("software", {}) or {}
        flash_method = dev.get("flash_method", "")
        prp_pkg = f"prp-{port}"
        has_prp_pkg = (device_root / prp_pkg / "package.toml").is_file()
        has_prp_image = (images_root / "prp" / port / "current").exists()
        if not has_prp_pkg and not has_prp_image and flash_method != "qemu":
            # Not a supported PeacockOS target with a PRP recovery image.
            continue

        name = status_dev.get("name") or dev.get("name") or port
        manufacturer = status_dev.get("manufacturer") or ""
        if not manufacturer:
            manufacturer = name.split(" ", 1)[0] if " " in name else ""
        codenames = list(dev.get("codenames") or [])
        if not codenames:
            code = status_dev.get("codename") or ""
            if code:
                codenames = [code]
        aliases = list(dev.get("aliases") or [port])
        if port not in aliases:
            aliases.append(port)
        vids = list(dev.get("usb_vids") or [])
        if not vids:
            vids = list(VENDOR_USB_VIDS.get(manufacturer.lower(), []))

        row = {
            "port": port,
            "name": name,
            "manufacturer": manufacturer,
            "arch": dev.get("architecture") or status.get("hardware", {}).get("architecture") or "",
            "status": dev.get("status") or status_sw.get("maturity") or "testing",
            "codenames": codenames,
            "aliases": aliases,
            "usb_vids": vids,
            "flash_method": flash_method,
            "prp_image": bool(has_prp_image or has_prp_pkg),
            "prp_package": prp_pkg if has_prp_pkg else "",
        }

        bootloader = None
        mk_pkg = f"minkernel-{port}"
        if (device_root / mk_pkg / "package.toml").is_file():
            bootloader = {
                "kind": "minkernel",
                "package": mk_pkg,
                "image": f"mk/{port}",
            }
        else:
            soc = dev.get("soc") or ""
            lk_pkg = f"lk2nd-{soc}" if soc else ""
            if lk_pkg and (device_root / lk_pkg / "package.toml").is_file():
                bootloader = {"kind": "lk2nd", "package": lk_pkg, "image": ""}
        row["bootloader"] = bootloader

        flash = dev_data.get("flash")
        if not isinstance(flash, dict):
            flash = {}
        if not flash:
            if flash_method.startswith("fastboot"):
                flash = {
                    "partitions": ["recovery"],
                    "require_product": "",
                    "boot_partition": "boot",
                    "lk2nd_partition": "lk2nd",
                    "lk2nd_split_boot": False,
                    "set_active": "",
                }
            elif flash_method == "adb-dd":
                flash = {"recovery_block": "/dev/block/by-name/recovery"}
            elif flash_method.startswith("heimdall"):
                flash = {"partitions": ["recovery"]}
        row["flash"] = flash
        rows.append(row)
    return rows


def render_devices_catalog(rows: list[dict], channel: str) -> str:
    lines = [
        "# Machine-readable device catalog for PeacockBuilder.",
        "# Generated by peacock-ports/tools/publish-images.py — do not edit.",
        "schema = 1",
        f"channel = {toml_string(channel)}",
    ]
    for row in rows:
        lines += [
            "",
            "[[device]]",
            f"port = {toml_string(row['port'])}",
            f"name = {toml_string(row['name'])}",
            f"manufacturer = {toml_string(row['manufacturer'])}",
            f"arch = {toml_string(row['arch'])}",
            f"status = {toml_string(row['status'])}",
            f"codenames = {toml_value(row['codenames'])}",
            f"aliases = {toml_value(row['aliases'])}",
            f"usb_vids = {toml_value(row['usb_vids'])}",
            f"flash_method = {toml_string(row['flash_method'])}",
        ]
        prp = f"{{ image = {toml_value(row['prp_image'])}"
        if row.get("prp_package"):
            prp += f", package = {toml_string(row['prp_package'])}"
        prp += " }"
        lines.append(f"prp = {prp}")
        boot = row.get("bootloader")
        if boot:
            parts = [f"kind = {toml_string(boot['kind'])}",
                     f"package = {toml_string(boot['package'])}"]
            if boot.get("image"):
                parts.append(f"image = {toml_string(boot['image'])}")
            lines.append("bootloader = { " + ", ".join(parts) + " }")
        else:
            lines.append('bootloader = { kind = "none" }')
        flash = row.get("flash") or {}
        if flash:
            lines.append("")
            lines.append("[device.flash]")
            for key in sorted(flash):
                lines.append(f"{key} = {toml_value(flash[key])}")
    return "\n".join(lines).rstrip("\n") + "\n"


def write_devices_catalog(
    ports_root: Path,
    live: Path,
    channel: str,
    sign_bin: Path,
    sign_key: Path,
    dry_run: bool,
) -> None:
    images_root = live / channel / "images"
    rows = collect_devices(ports_root, images_root)
    text = render_devices_catalog(rows, channel)
    catalog_path = live / channel / "devices.toml"
    if dry_run:
        print(f"plan devices.toml ({len(rows)} device(s))")
        return
    catalog_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = catalog_path.with_name(".devices.toml.tmp")
    tmp.write_text(text)
    os.chmod(tmp, 0o644)
    os.replace(tmp, catalog_path)
    sign_file(catalog_path, sign_bin, sign_key)
    print(f"published devices.toml ({len(rows)} device(s))")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", default=os.environ.get("PKGD_LIVE", DEFAULT_LIVE))
    parser.add_argument(
        "--ports-root",
        default=os.environ.get("PEACOCK_PORTS", DEFAULT_PORTS_ROOT),
        help="peacock-ports checkout to read device.toml/status.toml from",
    )
    parser.add_argument(
        "--channel", default=os.environ.get("PKGD_CHANNEL", "edge"),
        help="package channel to publish from (default: edge)",
    )
    parser.add_argument(
        "--arch", action="append", choices=ARCHES,
        help="limit to an architecture (repeatable; default: all)",
    )
    parser.add_argument(
        "--sign-bin", default=os.environ.get("FTR_SIGN", DEFAULT_SIGN_BIN)
    )
    parser.add_argument(
        "--sign-key",
        default=os.environ.get("PKGD_GENMIRROR_SEC", DEFAULT_SIGN_KEY),
    )
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    live = Path(args.live)
    images_root = live / args.channel / "images"
    sign_bin = Path(args.sign_bin)
    sign_key = Path(args.sign_key)
    arches = args.arch or list(ARCHES)

    if not args.dry_run:
        if not sign_bin.is_file():
            raise SystemExit(f"sign binary not found: {sign_bin}")
        if not sign_key.is_file():
            raise SystemExit(f"sign key not found: {sign_key}")
        images_root.mkdir(parents=True, exist_ok=True)

    indexes = load_arch_indexes(live, arches, args.channel)
    entries = []
    for arch, arch_dir, data in indexes:
        for entry in data.get("package", []):
            parsed = kind_for(entry.get("name", ""))
            if parsed is None:
                continue
            kind, device, _ = parsed
            entries.append((kind, device, version_key(entry.get("version", "")), arch, entry, arch_dir))
    entries.sort(key=lambda item: item[:4])

    published = []
    if not args.dry_run:
        lock_path = images_root / ".publish.lock"
        lock = lock_path.open("w")
        fcntl.flock(lock, fcntl.LOCK_EX)
    else:
        lock = None
    try:
        for kind, device, _, arch, entry, arch_dir in entries:
            dest = publish_entry(
                entry, arch, arch_dir, images_root, sign_bin, sign_key, args.dry_run
            )
            if dest is not None:
                published.append(dest)
        if not args.dry_run:
            update_current(images_root)
        write_index(images_root, sign_bin, sign_key, args.dry_run)
        write_devices_catalog(
            Path(args.ports_root), live, args.channel, sign_bin, sign_key, args.dry_run
        )
    finally:
        if lock is not None:
            fcntl.flock(lock, fcntl.LOCK_UN)
            lock.close()

    if not published:
        print("no PRP/MK image packages found")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
