"""Unit tests for tools/image-ci.py.

Run from the repository root:

    python3 -m unittest -v tools/test_image_ci.py
"""

from __future__ import annotations

import importlib.util
import io
import subprocess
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


class PushTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.resolver = image_ci.ToolResolver(ROOT)
        cls.targets, _ = image_ci.discover_targets(ROOT, include_ports=True)

    def plan(self, *paths):
        selected, tools, payloads = image_ci.affected_images(
            self.resolver, self.targets, set(paths)
        )
        return {t.package for t in selected}, tools, payloads

    def test_device_changes(self):
        self.assertEqual(self.plan("device/linux-xiaomi-daisy/patches/fix.patch"),
                         ({"linux-xiaomi-daisy", "prp-xiaomi-daisy"}, set(), {}))
        self.assertEqual(self.plan("device/xiaomi-ginkgo/device.toml",
                                   "device/prp-xiaomi-ginkgo/build.sh")[0],
                         {"device-xiaomi-ginkgo", "prp-xiaomi-ginkgo", "minkernel-xiaomi-ginkgo"})
        self.assertEqual(self.plan("device/minkernel-oppo-a16/package.toml")[0],
                         {"minkernel-oppo-a16"})

    def test_shared_dependencies(self):
        mk = {t.package for t in self.targets if t.kind == "mk"}
        prp = {t.package for t in self.targets if t.kind == "prp"}
        self.assertEqual(self.plan("base/llvm/build.sh"), (mk, {"llvm"}, {}))
        self.assertEqual(self.plan("base/peacock-splash/splash.c"),
                         (prp, set(), {"aarch64": {"peacock-splash"}}))
        self.assertEqual(self.plan("lib/build/bootloader.sh")[0], mk)
        self.assertEqual(self.plan("toolchains.toml")[0], mk | prp)

    def test_device_package_only(self):
        self.assertEqual(self.plan("device/xiaomi-daisy/hardware-init")[0],
                         {"device-xiaomi-daisy"})
        self.assertEqual(self.plan("device/xiaomi-daisy/status.toml",
                                   "device/xiaomi-daisy/image.jpg")[0], set())

    def test_new_device_dispatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "toolchains.toml").touch()
            def port(directory, name, extra=""):
                path = root / directory
                path.mkdir(parents=True)
                (path / "package.toml").write_text(f'[package]\nname = "{name}"\n' + extra)
                return path
            device = port("device/new-phone", "device-new-phone")
            (device / "device.toml").write_text('[device]\narchitecture = "aarch64"\n')
            port("device/linux-new-phone", "linux-new-phone")
            port("device/minkernel-new-phone", "minkernel-new-phone")
            prp = port("device/prp-new-phone", "prp-new-phone",
                       '[build]\nbuild_dep_packages = ["linux-new-phone-prp"]\n')
            port("base/custom-runtime", "custom-runtime")
            (prp / "build.sh").write_text(
                '"$FTR" install --root "$STAGE" --arch "$ARCH" custom-runtime\n')
            def dispatch_for(paths):
                with mock.patch.object(image_ci, "PORTS", root), \
                        mock.patch.object(image_ci, "changed_paths", return_value=paths), \
                        mock.patch.object(image_ci, "dispatch_and_wait", return_value={}) as dispatch:
                    image_ci.main(["--since", "a"*40, "--ref", "b"*40, "--dry-run", "--no-tools"])
                    return [(c.kwargs["package"], c.kwargs["arch"]) for c in dispatch.call_args_list]
            self.assertEqual(dispatch_for({str(p.relative_to(root)) for p in root.rglob("package.toml")}),
                             [(name, "aarch64") for name in (
                                 "custom-runtime", "linux-new-phone", "minkernel-new-phone",
                                 "prp-new-phone", "device-new-phone")])
            self.assertEqual(dispatch_for({"device/linux-new-phone/config"}),
                             [("linux-new-phone", "aarch64"), ("prp-new-phone", "aarch64")])
            self.assertEqual(dispatch_for({"base/custom-runtime/build.sh"}),
                             [("custom-runtime", "aarch64"), ("prp-new-phone", "aarch64")])

    def test_unrelated_push_never_contacts_mirror(self):
        with mock.patch.object(image_ci, "changed_paths", return_value={
            "blueprints/arch/desktop.sh", "device/prp-samsung-jflte/build.sh",
            "docs/publishing-images.md", ".github/workflows/images.yml",
        }), mock.patch.object(image_ci.urllib.request, "urlopen") as network:
            self.assertEqual(image_ci.main(["--since", "a"*40, "--ref", "b"*40]), 0)
            network.assert_not_called()

    def test_dispatch_changed_inputs_once_before_images(self):
        published = dict.fromkeys(self.resolver.required_host_packages(self.targets), "1")
        with mock.patch.object(image_ci, "changed_paths", return_value={
            "base/peacock-splash/build.sh", "base/cpio/package.toml",
        }), mock.patch.object(image_ci, "load_index", return_value=published), \
                mock.patch.object(image_ci, "dispatch_and_wait", return_value={}) as dispatch:
            image_ci.main(["--dry-run", "--since", "a"*40, "--ref", "b"*40])
            jobs = [c.kwargs for c in dispatch.call_args_list]
            self.assertTrue(all(j["ref"] == "b"*40 for j in jobs))
            self.assertEqual([(j["arch"], j["package"]) for j in jobs],
                             [("x86_64", "cpio"), ("aarch64", "peacock-splash")] +
                             [(t.arch, t.package) for t in self.targets if t.kind == "prp"])

    def test_push_range_includes_renames_and_earlier_commits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", tmp, "-c", "user.name=CI", "-c", "user.email=ci@example.org",
                     "-c", "commit.gpgsign=false", *args], text=True).strip()
            git("init", "-q")
            (root / "old").touch()
            git("add", "old")
            git("commit", "-qm", "start")
            before = git("rev-parse", "HEAD")
            git("mv", "old", "new name")
            git("commit", "-qm", "rename")
            (root / "last").touch()
            git("add", "last")
            git("commit", "-qm", "last")
            after = git("rev-parse", "HEAD")
            self.assertEqual(image_ci.changed_paths(root, before, after),
                             {"old", "new name", "last"})
            self.assertIsNone(image_ci.changed_paths(root, "0"*40, after))
            self.assertIsNone(image_ci.changed_paths(root, "1"*40, after))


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
