"""Unit tests for tools/publish-images.py device catalog generation.

Run from the repository root:

    python3 -m unittest -v tools/test_publish_images.py
"""

from __future__ import annotations

import importlib.util
import os
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tools" / "publish-images.py"


def load_module():
    spec = importlib.util.spec_from_file_location("publish_images", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


publish_images = load_module()


class DeviceCatalogTest(unittest.TestCase):
    def make_ports(self, tmp: Path) -> Path:
        ports = tmp / "ports"
        dev = ports / "device" / "acme-foo"
        dev.mkdir(parents=True)
        (dev / "device.toml").write_text(
            '[device]\n'
            'name = "Acme Foo"\n'
            'architecture = "aarch64"\n'
            'soc = "sm1234"\n'
            'status = "testing"\n'
            'flash_method = "fastboot-bootimg"\n'
            'codenames = ["foo"]\n'
            'aliases = ["acme-foo"]\n'
            'usb_vids = ["1234"]\n'
            '\n[flash]\n'
            'partitions = ["recovery"]\n'
            'require_product = "MinKernel"\n'
            'boot_partition = "boot_a"\n'
            'lk2nd_split_boot = false\n'
            'set_active = ""\n'
        )
        (dev / "status.toml").write_text(
            '[device]\ncodename = "foo"\nname = "Acme Foo"\nmanufacturer = "Acme"\n'
            '\n[software]\nmaturity = "testing"\n'
        )
        for pkg in ("prp-acme-foo", "minkernel-acme-foo"):
            pkg_dir = ports / "device" / pkg
            pkg_dir.mkdir()
            (pkg_dir / "package.toml").write_text(
                f'[package]\nname = "{pkg}"\nversion = "1.0"\n'
            )
        # A firmware-only port with no PRP package must be skipped.
        other = ports / "device" / "firmware-acme-foo"
        other.mkdir(parents=True)
        (other / "device.toml").write_text(
            '[device]\nname = "Firmware"\nflash_method = "fastboot-bootimg"\n'
        )
        return ports

    def test_collect_and_render_catalog(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            ports = self.make_ports(tmp_path)
            images = tmp_path / "live" / "edge" / "images"
            rows = publish_images.collect_devices(ports, images)
            self.assertEqual([r["port"] for r in rows], ["acme-foo"])
            row = rows[0]
            self.assertEqual(row["codenames"], ["foo"])
            self.assertEqual(row["usb_vids"], ["1234"])
            self.assertEqual(row["bootloader"]["kind"], "minkernel")
            self.assertEqual(row["bootloader"]["image"], "mk/acme-foo")
            self.assertEqual(row["flash"]["require_product"], "MinKernel")

            text = publish_images.render_devices_catalog(rows, "edge")
            parsed = tomllib.loads(text)
            self.assertEqual(parsed["schema"], 1)
            self.assertEqual(parsed["channel"], "edge")
            dev = parsed["device"][0]
            self.assertEqual(dev["port"], "acme-foo")
            self.assertTrue(dev["prp"]["image"])
            self.assertEqual(dev["flash"]["partitions"], ["recovery"])
            self.assertFalse(dev["flash"]["lk2nd_split_boot"])

    def test_missing_flash_section_uses_method_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            dev = tmp_path / "ports" / "device" / "acme-bar"
            dev.mkdir(parents=True)
            (dev / "device.toml").write_text(
                '[device]\nname = "Acme Bar"\narchitecture = "armv7"\n'
                'soc = "msm8960"\nstatus = "stable"\nflash_method = "adb-dd"\n'
            )
            pkg = tmp_path / "ports" / "device" / "prp-acme-bar"
            pkg.mkdir()
            (pkg / "package.toml").write_text(
                '[package]\nname = "prp-acme-bar"\nversion = "1.0"\n'
            )
            rows = publish_images.collect_devices(tmp_path / "ports", tmp_path / "live")
            self.assertEqual(len(rows), 1)
            row = rows[0]
            self.assertEqual(row["flash"], {"recovery_block": "/dev/block/by-name/recovery"})
            self.assertEqual(row["aliases"], ["acme-bar"])
            self.assertIsNone(row["bootloader"])

    def test_write_catalog_signs_and_writes_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            ports = self.make_ports(tmp_path)
            live = tmp_path / "live"
            sign_bin = tmp_path / "fake-sign"
            sign_bin.write_text(
                "#!/bin/sh\n"
                "printf 'untrusted comment: fake\\nAAAA\\n' > \"$3\"\n"
            )
            os.chmod(sign_bin, 0o755)
            sign_key = tmp_path / "fake.sec"
            sign_key.write_text("secret")
            publish_images.write_devices_catalog(
                ports, live, "edge", sign_bin, sign_key, dry_run=False
            )
            catalog = live / "edge" / "devices.toml"
            sig = live / "edge" / "devices.toml.sig"
            self.assertTrue(catalog.is_file())
            self.assertTrue(sig.is_file())
            parsed = tomllib.loads(catalog.read_text())
            self.assertEqual(parsed["device"][0]["port"], "acme-foo")
            self.assertIn("fake", sig.read_text())


if __name__ == "__main__":
    unittest.main()
