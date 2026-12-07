"""Unit tests for pkg-worker sandbox selection.

Run from this directory:

    python3 -m unittest -v test_worker.py
"""

from __future__ import annotations

import json
import sys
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


class PublishImagesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.ports = Path(self.tmp.name)
        (self.ports / "tools").mkdir()
        self.script = self.ports / "tools/publish-images.py"
        self.script.write_text("")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_signing_paths_are_passed_explicitly(self) -> None:
        with mock.patch.object(worker, "run_cmd") as run_cmd:
            worker.publish_images(self.ports, mock.Mock())
        argv = run_cmd.call_args.args[0]
        self.assertEqual(argv[0], sys.executable)
        self.assertEqual(argv[1], self.script)
        self.assertEqual(argv[argv.index("--live") + 1], str(worker.LIVE))
        self.assertEqual(
            argv[argv.index("--sign-bin") + 1], str(worker.BIN / "ftr-sign")
        )
        self.assertEqual(
            argv[argv.index("--sign-key") + 1], str(worker.GENMIRROR_SEC)
        )


class BuildDirCleanupTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.build_root = self.root / "build"
        self.build_root.mkdir()
        self.patch = mock.patch.object(worker, "FEATHER_WORK", self.root)
        self.patch.start()

    def tearDown(self) -> None:
        self.patch.stop()
        self.tmp.cleanup()

    def test_published_build_dir_is_removed(self) -> None:
        stem = "peacock-init-0.3.3-1-aarch64"
        build_dir = self.build_root / stem
        (build_dir / "stage").mkdir(parents=True)
        worker.cleanup_feather_build_dirs([stem], mock.Mock())
        self.assertFalse(build_dir.exists())

    def test_missing_build_dir_is_ignored(self) -> None:
        worker.cleanup_feather_build_dirs(["ghost-1.0-1-aarch64"], mock.Mock())

    def test_unrelated_build_dirs_are_kept(self) -> None:
        keep = self.build_root / "linux-1.0-1-aarch64"
        keep.mkdir()
        worker.cleanup_feather_build_dirs(["ghost-1.0-1-aarch64"], mock.Mock())
        self.assertTrue(keep.is_dir())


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
            channel="edge",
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


class NativeLayoutTest(unittest.TestCase):
    def test_repo_arch_spellings(self) -> None:
        self.assertEqual(worker.native_repo_arch("debian"), "arm64")
        self.assertEqual(worker.native_repo_arch("kali"), "arm64")
        for flavor in ("arch", "alpine", "fedora", "opensuse", "void"):
            self.assertEqual(worker.native_repo_arch(flavor), "aarch64")
        self.assertEqual(worker.native_build_arch("arm64"), "aarch64")

    def test_unknown_flavor_is_rejected(self) -> None:
        with self.assertRaises(worker.BuildError):
            worker.native_repo_arch("gentoo")

    def test_alpine_stage_is_channel_root(self) -> None:
        stage = worker.native_stage_dir("alpine", "edge", "aarch64")
        self.assertEqual(stage.name, "edge")
        self.assertEqual(stage.parent.name, "alpine")
        live = worker.native_live_dir("alpine", "edge", "aarch64")
        self.assertEqual(live.parts[-2:], ("alpine", "edge"))

    def test_other_stage_has_repo_arch(self) -> None:
        stage = worker.native_stage_dir("debian", "edge", "arm64")
        self.assertEqual(stage.parts[-3:], ("debian", "edge", "arm64"))

    def test_alpine_build_uses_the_signing_key(self) -> None:
        argv = worker.native_build_argv(
            Path("/ports"), "alpine", Path("/out"), ["peacock-mobile-de"]
        )
        self.assertIn("--sign-key", argv)
        self.assertIn(str(worker.NATIVE_ALPINE_KEY), argv)
        self.assertIn("--arch", argv)
        self.assertEqual(argv[argv.index("--arch") + 1], "aarch64")

    def test_debian_build_has_no_signing_key(self) -> None:
        argv = worker.native_build_argv(
            Path("/ports"), "debian", Path("/out"), ["peacock-mobile-de"]
        )
        self.assertNotIn("--sign-key", argv)
        self.assertEqual(argv[argv.index("--arch") + 1], "aarch64")


class NativePortDiscoveryTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self._port(
            "base", "peacock-mobile-de",
            '[package]\nname = "peacock-mobile-de"\nversion = "1.0.0"\n'
            '[native]\nlicense = "MIT"\narch = ["any"]\n',
        )
        self._port(
            "base", "native-arch-only",
            '[package]\nname = "native-arch-only"\nversion = "1.0.0"\n'
            'flavor = ["arch"]\n[native]\nlicense = "MIT"\n',
        )
        self._port(
            "base", "feather-only",
            '[package]\nname = "feather-only"\nversion = "1.0.0"\n',
        )
        self._port(
            "blueprints", "ignored",
            '[package]\nname = "ignored"\nversion = "1.0.0"\n[native]\n',
        )

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _port(self, category: str, name: str, text: str) -> None:
        port = self.root / category / name
        port.mkdir(parents=True)
        (port / "package.toml").write_text(text, encoding="utf-8")

    def test_discovers_native_ports_and_marks_noarch(self) -> None:
        packages = worker.native_port_packages(self.root, "alpine")
        self.assertIn("peacock-mobile-de", packages)
        self.assertTrue(packages["peacock-mobile-de"]["noarch"])
        self.assertNotIn("feather-only", packages)
        self.assertNotIn("ignored", packages)
        self.assertNotIn("native-arch-only", packages)

    def test_flavor_specific_port_is_selected_for_its_flavor(self) -> None:
        packages = worker.native_port_packages(self.root, "arch")
        self.assertIn("native-arch-only", packages)


class NativeArtifactTest(unittest.TestCase):
    def setUp(self) -> None:
        self.packages = {
            "peacock-mobile-de": {},
            "peacock-mobile-de-extra": {},
            "peacock-sddm-theme-peacock-phone": {},
        }

    def test_longest_package_name_wins(self) -> None:
        self.assertEqual(
            worker.native_artifact_owner(
                "peacock-mobile-de-extra-1.0.0-r1.apk",
                self.packages,
                ".apk",
            ),
            "peacock-mobile-de-extra",
        )

    def test_debian_underscore_separator(self) -> None:
        self.assertEqual(
            worker.native_artifact_owner(
                "peacock-sddm-theme-peacock-phone_1.0.6-1_all.deb",
                self.packages,
                ".deb",
            ),
            "peacock-sddm-theme-peacock-phone",
        )

    def test_signature_companion_resolves(self) -> None:
        self.assertEqual(
            worker.native_artifact_owner(
                "peacock-mobile-de-1.0.0-1-any.pkg.tar.zst.sig",
                self.packages,
                ".pkg.tar.zst",
            ),
            "peacock-mobile-de",
        )

    def test_unrelated_file_is_not_owned(self) -> None:
        self.assertIsNone(
            worker.native_artifact_owner("README.md", self.packages, ".apk")
        )

    def test_artifact_target_resolves_to_package(self) -> None:
        self.assertEqual(
            worker.native_resolve_target(
                "peacock-mobile-de_1.0.0-1_all.deb",
                self.packages,
                ".deb",
            ),
            "peacock-mobile-de",
        )

    def test_unknown_target_is_rejected(self) -> None:
        with self.assertRaises(worker.BuildError):
            worker.native_resolve_target("missing", self.packages, ".deb")


class NativeMetadataTest(unittest.TestCase):
    def test_arch_metadata_and_excludes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            (stage / "peacock-native.db.tar.gz").write_bytes(b"db")
            (stage / "peacock-native.db.tar.gz.sig").write_bytes(b"sig")
            (stage / "peacock-native.db").symlink_to("peacock-native.db.tar.gz")
            (stage / "peacock-native.files.tar.gz").write_bytes(b"files")
            (stage / "peacock-native.gpg").write_bytes(b"key")
            (stage / "peacock-native.gpg.asc").write_bytes(b"asc")
            (stage / "pkg.pkg.tar.zst").write_bytes(b"pkg")
            rel = set(worker.native_metadata_relpaths("arch", stage, "aarch64"))
            self.assertIn(Path("peacock-native.db.tar.gz"), rel)
            self.assertIn(Path("peacock-native.gpg"), rel)
            self.assertIn(Path("peacock-native.gpg.asc"), rel)
            self.assertNotIn(Path("pkg.pkg.tar.zst"), rel)
            excludes = worker.native_metadata_excludes("arch", "aarch64")
            self.assertIn("/peacock-native.db*", excludes)
            self.assertIn("/peacock-native.gpg", excludes)

    def test_alpine_metadata_lives_in_arch_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            (stage / "aarch64").mkdir()
            (stage / "aarch64/APKINDEX.tar.gz").write_bytes(b"index")
            (stage / "aarch64/peacock-native.rsa.pub").write_bytes(b"key")
            (stage / "noarch").mkdir()
            (stage / "noarch/pkg.apk").write_bytes(b"pkg")
            rel = set(worker.native_metadata_relpaths("alpine", stage, "aarch64"))
            self.assertEqual(
                rel,
                {
                    Path("aarch64/APKINDEX.tar.gz"),
                    Path("aarch64/peacock-native.rsa.pub"),
                },
            )
            self.assertIn(
                "/aarch64/APKINDEX.tar.gz",
                worker.native_metadata_excludes("alpine", "aarch64"),
            )

    def test_debian_metadata_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            for name in (
                "Packages", "Packages.gz", "Release", "Release.gpg",
                "InRelease", "peacock-native.asc",
            ):
                (stage / name).write_bytes(name.encode())
            rel = set(worker.native_metadata_relpaths("debian", stage, "arm64"))
            self.assertIn(Path("InRelease"), rel)
            self.assertIn(Path("peacock-native.asc"), rel)
            excludes = worker.native_metadata_excludes("debian", "arm64")
            self.assertIn("/InRelease", excludes)

    def test_rpm_metadata_includes_repodata(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            (stage / "repodata").mkdir()
            (stage / "repodata/repomd.xml").write_bytes(b"xml")
            (stage / "repodata/repomd.xml.asc").write_bytes(b"sig")
            (stage / "RPM-GPG-KEY-peacock-native").write_bytes(b"key")
            rel = set(worker.native_metadata_relpaths("fedora", stage, "aarch64"))
            self.assertIn(Path("repodata/repomd.xml"), rel)
            self.assertIn(Path("repodata/repomd.xml.asc"), rel)
            self.assertIn(Path("RPM-GPG-KEY-peacock-native"), rel)
            self.assertIn(
                "/repodata/",
                worker.native_metadata_excludes("fedora", "aarch64"),
            )

    def test_void_metadata_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp)
            (stage / "aarch64-repodata").write_bytes(b"index")
            (stage / "peacock-native.plist").write_bytes(b"key")
            rel = set(worker.native_metadata_relpaths("void", stage, "aarch64"))
            self.assertEqual(
                rel,
                {Path("aarch64-repodata"), Path("peacock-native.plist")},
            )
            excludes = worker.native_metadata_excludes("void", "aarch64")
            self.assertIn("/aarch64-repodata", excludes)


class NativeKeyPinTest(unittest.TestCase):
    def test_reads_pin_and_key_name(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            blueprint = root / "blueprints/arch"
            blueprint.mkdir(parents=True)
            (blueprint / "configure.toml").write_text(
                '[native]\nkey_name = "peacock-native.gpg"\n'
                'key_sha256 = "ABC123"\n',
                encoding="utf-8",
            )
            pin, name = worker.native_key_pin(root, "arch")
            self.assertEqual(pin, "abc123")
            self.assertEqual(name, "peacock-native.gpg")

    def test_missing_native_table_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            blueprint = root / "blueprints/arch"
            blueprint.mkdir(parents=True)
            (blueprint / "configure.toml").write_text(
                'channel = "edge"\n', encoding="utf-8"
            )
            self.assertEqual(worker.native_key_pin(root, "arch"), ("", ""))


class NativeVoidKeyTest(unittest.TestCase):
    # The published Void native repo key. Its modulus has the high bit set,
    # so the SSH encoding needs the leading zero byte.
    PEM = b"""-----BEGIN PUBLIC KEY-----
MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAwOlbaS8ookYVq+bKa2Lx
J2gKoJtmcifeJKIL/8DgKCgHJJtkhI95beLcgOnU9DP0o14SuN3x/wjPO5e2fuaE
I/ZByOiUzsycxkdj/yZYzXbq+kkooNUQ8xXhqIlQ9nNW8vcc7vsAbA1WJwqsXaf9
hBNitETh16jq8QiOqy0RRel64SeNxSBPhIYq2rxL8p8hSHqJJnfsqtijrDjQ2bjh
J63qm8OtblwdL1f5qDFkjCGiW1XnkXetu6hMkfUDRMooulCeM2YPFFAiu9QeIy7N
xgTuN3B745yO/I12ygIFzi1LM3BN3nu+rOUVznRBu7m5QjlgKn3v6nFLUPTue1PB
gozeDkU4CrA/5r/GeYY8vEh2Vx6Cxpts7er47j4vNN4jolMXylXOW2xhIv3IVWAE
FXJHRtstH224WBucwb99IqgkiQhipkMyNSYhMlgoZ/0s4K3gdn2Nlt2PQd/975c8
M4XTJI7+3O2r21aMkHZWmYWPhNFtu1YvpIDROrWFIySKUToEbjavpl8LbJewYZH5
WVvV6+WqsCjN+eWqfllwcXVcf3YXBoVKHXgL3JUPhEJegRPrRqfoWO0K0GjHhVuA
O3iAOmm2OGIg1/r7jc/pwkaJl/+ifUV+vY38TOpe8kbrjY7uEv4ByYMcljUQzGy9
ma/hDJu85Ipw0lMjIuigBRkCAwEAAQ==
-----END PUBLIC KEY-----
"""

    def test_matches_xbps_fingerprint(self) -> None:
        self.assertEqual(
            worker.void_key_fingerprint(self.PEM),
            "bd:80:ff:94:63:f9:08:1c:29:e5:89:84:62:d7:26:ff",
        )

    def test_rejects_a_non_key(self) -> None:
        with self.assertRaises(worker.BuildError):
            worker.void_key_fingerprint(b"not a key")


class NativeDebControlTest(unittest.TestCase):
    def _deb(self, path: Path, control: str) -> None:
        import io
        import tarfile

        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode="w:xz") as archive:
            data = control.encode()
            info = tarfile.TarInfo("./control")
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
        payload = buffer.getvalue()

        def member(name: str, data: bytes) -> bytes:
            header = (
                name.ljust(16).encode("ascii")
                + b"0".ljust(12)
                + b"0".ljust(6)
                + b"0".ljust(6)
                + b"100644".ljust(8)
                + str(len(data)).ljust(10).encode("ascii")
                + b"`\n"
            )
            return header + data + (b"\n" if len(data) % 2 else b"")

        path.write_bytes(
            b"!<arch>\n"
            + member("debian-binary", b"2.0\n")
            + member("control.tar.xz", payload)
            + member("data.tar.xz", b"")
        )

    def test_extracts_control_without_dpkg(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            deb = Path(tmp) / "test.deb"
            self._deb(
                deb,
                "Package: test\nVersion: 1.0-1\nArchitecture: all\n"
                "Description: test package\n",
            )
            control = worker.deb_control(deb)
            self.assertIn("Package: test", control)
            self.assertIn("Description: test package", control)


class PkgdNativePathTest(unittest.TestCase):
    def setUp(self) -> None:
        import pkgd

        self.pkgd = pkgd

    def test_native_channel_root(self) -> None:
        self.assertEqual(
            self.pkgd.parse_package_path("/native/debian/edge/arm64/"),
            ("native", "debian", "edge", "arm64", ""),
        )

    def test_native_package_target(self) -> None:
        self.assertEqual(
            self.pkgd.parse_package_path(
                "/native/arch/edge/aarch64/peacock-mobile-de"
            ),
            ("native", "arch", "edge", "aarch64", "peacock-mobile-de"),
        )

    def test_native_arch_must_match_flavor(self) -> None:
        with self.assertRaises(self.pkgd.BadRequest) as caught:
            self.pkgd.parse_package_path("/native/debian/edge/aarch64/")
        self.assertEqual(caught.exception.status, 422)

    def test_unknown_native_flavor_is_rejected(self) -> None:
        with self.assertRaises(self.pkgd.BadRequest) as caught:
            self.pkgd.parse_package_path("/native/gentoo/edge/aarch64/")
        self.assertEqual(caught.exception.status, 422)

    def test_native_path_requires_arch(self) -> None:
        with self.assertRaises(self.pkgd.BadRequest) as caught:
            self.pkgd.parse_package_path("/native/arch/edge")
        self.assertEqual(caught.exception.status, 404)


class NativeConfigTest(unittest.TestCase):
    def test_writes_native_work_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / "state/peacock-native.json"
            work = Path(tmp) / "native/peacock"
            with (
                mock.patch.object(worker, "NATIVE_CONFIG", cfg),
                mock.patch.object(worker, "NATIVE_WORK", work),
            ):
                worker.write_native_config()

            self.assertEqual(
                json.loads(cfg.read_text(encoding="utf-8")),
                {"work_dir": str(work)},
            )
            self.assertTrue(work.is_dir())
            self.assertEqual(cfg.stat().st_mode & 0o777, 0o644)


if __name__ == "__main__":
    unittest.main()
