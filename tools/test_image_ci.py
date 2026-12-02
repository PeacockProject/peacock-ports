"""Unit tests for tools/image-ci.py.

Run from the repository root:

    python3 -m unittest -v tools/test_image_ci.py
"""

from __future__ import annotations

import importlib.util
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tools" / "image-ci.py"


def load_image_ci():
    spec = importlib.util.spec_from_file_location("image_ci", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    sys.modules["image_ci"] = module
    spec.loader.exec_module(module)
    return module


image_ci = load_image_ci()


class DiscoverTest(unittest.TestCase):
    def test_reads_arch_from_device_toml_and_skips_unsupported(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for device, arch in (("foo", "aarch64"), ("bar", "armv7")):
                device_dir = root / "device" / device
                device_dir.mkdir(parents=True)
                (device_dir / "device.toml").write_text(
                    f'[device]\nname = "{device}"\narchitecture = "{arch}"\n'
                )
            for name in ("prp-foo", "minkernel-foo", "prp-bar"):
                port = root / "device" / name
                port.mkdir()
                (port / "package.toml").write_text(
                    f'[package]\nname = "{name}"\nversion = "1.0"\n'
                )

            targets, skipped = image_ci.discover_targets(root)

            self.assertEqual(
                [(t.package, t.arch, t.kind) for t in targets],
                [("minkernel-foo", "aarch64", "mk"),
                 ("prp-foo", "aarch64", "prp")],
            )
            self.assertEqual(len(skipped), 1)
            self.assertIn("prp-bar", skipped[0])
            self.assertIn("armv7", skipped[0])

    def test_missing_device_manifest_is_an_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            port = root / "device" / "prp-ghost"
            port.mkdir(parents=True)
            (port / "package.toml").write_text(
                '[package]\nname = "prp-ghost"\nversion = "1.0"\n'
            )
            with self.assertRaises(image_ci.CiError):
                image_ci.discover_targets(root)


class ToolResolverTest(unittest.TestCase):
    def setUp(self) -> None:
        self.resolver = image_ci.ToolResolver(ROOT)

    def test_cross_toolchain_capability(self) -> None:
        manifest = {
            "package": {"name": "prp-foo"},
            "build": {"target_arch": "aarch64", "capabilities": ["c-toolchain"]},
        }
        packages = self.resolver.capability_packages(manifest, "aarch64")
        self.assertEqual(packages, {"cross-gcc-aarch64"})

    def test_host_arch_capability_uses_native_toolchain(self) -> None:
        manifest = {
            "package": {"name": "host-foo"},
            "build": {"capabilities": ["c-toolchain"]},
        }
        packages = self.resolver.capability_packages(manifest, "x86_64")
        self.assertEqual(packages, {"gcc"})

    def test_dependency_order_builds_zig_before_mkbootimg(self) -> None:
        order = image_ci.dependency_order(
            {"mkbootimg", "zig"}, self.resolver, published=set()
        )
        self.assertLess(order.index("zig"), order.index("mkbootimg"))

    def test_runtime_library_dependency_is_ordered_first(self) -> None:
        order = image_ci.dependency_order(
            {"llvm", "libxml2"}, self.resolver, published=set()
        )
        self.assertLess(order.index("libxml2"), order.index("llvm"))

    def test_image_tools_include_llvm_runtime_libs(self) -> None:
        targets, _ = image_ci.discover_targets(ROOT)
        needed = self.resolver.required_host_packages(targets)
        for name in ("llvm", "libxml2", "mkbootimg", "zig", "kmod"):
            self.assertIn(name, needed)

    def test_published_tool_is_skipped(self) -> None:
        order = image_ci.dependency_order(
            {"mkbootimg"}, self.resolver, published={"zig"}
        )
        self.assertEqual(order, ["mkbootimg"])

    def test_unknown_tool_without_port_is_an_error(self) -> None:
        with self.assertRaises(image_ci.CiError):
            image_ci.dependency_order({"no-such-tool"}, self.resolver, set())


class IndexTest(unittest.TestCase):
    def test_load_index_parses_package_entries(self) -> None:
        payload = (
            b'[repo]\nname = "peacock"\n\n'
            b'[[package]]\nname = "zig"\nversion = "0.15.2-1"\n'
        )
        response = mock.MagicMock()
        response.__enter__.return_value = io.BytesIO(payload)
        response.__exit__.return_value = False
        with mock.patch.object(image_ci.urllib.request, "urlopen", return_value=response):
            index = image_ci.load_index("https://example.invalid", "x86_64")
        self.assertEqual(index, {"zig": "0.15.2-1"})

    def test_dry_run_does_not_contact_pkgd(self) -> None:
        plan = image_ci.dispatch_and_wait(
            base_url="https://example.invalid",
            token="",
            arch="aarch64",
            package="prp-foo",
            ref="a" * 40,
            timeout=1,
            poll_interval=0,
            dry_run=True,
        )
        self.assertEqual(plan["status"], "planned")


if __name__ == "__main__":
    unittest.main()
