"""Unit tests for pkg-worker sandbox selection.

Run from this directory:

    python3 -m unittest -v test_worker.py
"""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import worker


class SandboxSelectionTest(unittest.TestCase):
    def setUp(self) -> None:
        # Pick a target that is foreign on this test host.
        self.foreign = "x86_64" if worker.HOST_ARCH == "aarch64" else "aarch64"

    def test_foreign_target_defaults_to_qemu_rootfs(self) -> None:
        rootfs = worker.sandbox_rootfs_for({}, self.foreign)
        self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / self.foreign)
        self.assertEqual(
            worker.sandbox_chroot_arch({}, self.foreign), self.foreign
        )

    def test_manifest_cross_build_uses_host_rootfs(self) -> None:
        manifest = {"build": {"use_qemu": False}}
        rootfs = worker.sandbox_rootfs_for(manifest, self.foreign)
        self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / worker.HOST_ARCH)
        self.assertEqual(
            worker.sandbox_chroot_arch(manifest, self.foreign), worker.HOST_ARCH
        )

    def test_cross_compile_prefix_implies_host_rootfs(self) -> None:
        manifest = {"build": {"cross_compile": "aarch64-linux-gnu-"}}
        rootfs = worker.sandbox_rootfs_for(manifest, self.foreign)
        self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / worker.HOST_ARCH)

    def test_manifest_qemu_uses_target_rootfs(self) -> None:
        manifest = {"build": {"use_qemu": True}}
        rootfs = worker.sandbox_rootfs_for(manifest, self.foreign)
        self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / self.foreign)

    def test_host_target_uses_host_rootfs(self) -> None:
        rootfs = worker.sandbox_rootfs_for({}, worker.HOST_ARCH)
        self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / worker.HOST_ARCH)

    def test_build_dep_packages_uses_sandbox(self) -> None:
        for deps in (["util-linux"], "util-linux"):
            rootfs = worker.sandbox_rootfs_for(
                {"build": {"build_dep_packages": deps}}, self.foreign
            )
            self.assertEqual(rootfs, worker.SANDBOX_ROOTFS_DIR / self.foreign)

    def test_invalid_build_dep_packages_shape_is_rejected(self) -> None:
        with self.assertRaises(worker.BuildError):
            worker.build_dep_packages({"build": {"build_dep_packages": 1}})


class FlavorSelectionTest(unittest.TestCase):
    def test_defaults_to_arch(self) -> None:
        self.assertEqual(worker.choose_flavors({}), ["arch"])

    def test_arch_flavor_is_accepted(self) -> None:
        self.assertEqual(
            worker.choose_flavors({"package": {"flavor": ["arch"]}}), ["arch"]
        )

    def test_non_arch_flavor_is_rejected(self) -> None:
        with self.assertRaises(worker.BuildError):
            worker.choose_flavors({"package": {"flavor": ["alpine"]}})


class BuildCommandTest(unittest.TestCase):
    def test_sandbox_command_uses_config_and_rootfs(self) -> None:
        rootfs = worker.SANDBOX_ROOTFS_DIR / "aarch64"
        argv = worker.feather_build_argv(
            "peacock-splash", "aarch64", "arch", rootfs
        )
        self.assertEqual(argv[0], str(worker.BIN / "peacock-feather"))
        self.assertIn("--config", argv)
        self.assertIn(str(worker.SANDBOX_CONFIG), argv)
        self.assertIn("--sandbox", argv)
        self.assertIn("--sandbox-rootfs", argv)
        self.assertIn(str(rootfs), argv)
        self.assertIn("peacock-splash", argv)
        self.assertNotIn("feather-jail", " ".join(argv))


class PortTargetResolutionTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for category, name in (
            ("base", "zig"),
            ("base", "prp-oppo-a16"),
            ("device", "prp-oppo-a16-debug"),
        ):
            port = self.root / category / name
            port.mkdir(parents=True)
            (port / "package.toml").write_text(
                f'[package]\nname = "{name}"\nversion = "1.2.3"\n',
                encoding="utf-8",
            )

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_bare_package_name_resolves(self) -> None:
        port = worker.find_port_dir_for_target("zig", self.root)
        self.assertEqual(port, self.root / "base/zig")

    def test_archive_target_resolves_without_live_archive(self) -> None:
        port = worker.find_port_dir_for_target(
            "zig-1.2.3-1-x86_64.feather", self.root
        )
        self.assertEqual(port, self.root / "base/zig")

    def test_longest_port_name_prefix_wins(self) -> None:
        port = worker.find_port_dir_for_target(
            "prp-oppo-a16-debug-1.2.3-1-aarch64.feather", self.root
        )
        self.assertEqual(port, self.root / "device/prp-oppo-a16-debug")

    def test_unknown_target_is_not_resolved(self) -> None:
        self.assertIsNone(
            worker.find_port_dir_for_target("missing-1.0-1-aarch64.feather", self.root)
        )

    def test_declared_package_name_resolves_to_port_directory(self) -> None:
        # Device ports live at device/<codename> but declare device-<codename>.
        port = self.root / "device" / "ginkgo"
        port.mkdir(parents=True)
        (port / "package.toml").write_text(
            '[package]\nname = "device-ginkgo"\nversion = "1.0.0"\n',
            encoding="utf-8",
        )
        self.assertEqual(worker.find_port_dir("device-ginkgo", self.root), port)
        self.assertEqual(worker.find_port_dir("ginkgo", self.root), port)


class QueueRefTest(unittest.TestCase):
    def setUp(self) -> None:
        import jobqueue

        self.jobqueue = jobqueue
        self.tmp = tempfile.TemporaryDirectory()
        self.db = Path(self.tmp.name) / "queue.sqlite"
        self.patch = mock.patch.object(jobqueue, "DB_PATH", str(self.db))
        self.patch.start()
        jobqueue.init()

    def tearDown(self) -> None:
        self.patch.stop()
        self.tmp.cleanup()

    def _enqueue(self, ref: str):
        return self.jobqueue.enqueue(
            kind="feather",
            flavor="",
            channel="peacock",
            arch="x86_64",
            target="zig",
            requested_by="test",
            request_ip="127.0.0.1",
            ref=ref,
        )

    def test_different_refs_do_not_dedupe(self) -> None:
        first, created = self._enqueue("a" * 40)
        self.assertTrue(created)
        second, created = self._enqueue("b" * 40)
        self.assertTrue(created)
        self.assertNotEqual(first["job_uuid"], second["job_uuid"])

    def test_same_ref_dedupes(self) -> None:
        first, created = self._enqueue("a" * 40)
        self.assertTrue(created)
        second, created = self._enqueue("a" * 40)
        self.assertFalse(created)
        self.assertEqual(first["job_uuid"], second["job_uuid"])
        self.assertEqual(second["ref"], "a" * 40)


class SandboxConfigTest(unittest.TestCase):
    def test_writes_feather_work_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "state/peacock-sandbox.json"
            work = Path(tmp) / "feather/peacock"
            with (
                mock.patch.object(worker, "SANDBOX_CONFIG", cfg),
                mock.patch.object(worker, "FEATHER_WORK", work),
            ):
                worker.write_sandbox_config()

            self.assertEqual(
                json.loads(cfg.read_text(encoding="utf-8")),
                {"work_dir": str(work)},
            )
            self.assertEqual(cfg.stat().st_mode & 0o777, 0o644)


if __name__ == "__main__":
    unittest.main()
