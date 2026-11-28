#!/usr/bin/env python3
"""Keep the Alpine native-package blueprint in sync with the selection file.

Run from the peacock-ports root:

    python3 tests/native_blueprint_test.py
"""

from __future__ import annotations

import pathlib
import re
import sys
import tomllib
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "tools"))

import native_packages  # noqa: E402

STAGE_SCRIPT = REPO_ROOT / "blueprints" / "alpine" / "native-packages.sh"
INSTALL_TOML = REPO_ROOT / "blueprints" / "alpine" / "install.toml"
CONFIGURE_TOML = REPO_ROOT / "blueprints" / "alpine" / "configure.toml"


def _stage_packages(name: str) -> list[str]:
    text = STAGE_SCRIPT.read_text(encoding="utf-8")
    match = re.search(rf'^{name}="([^"]*)"$', text, re.MULTILINE)
    if not match:
        raise AssertionError(f"{STAGE_SCRIPT}: missing {name}=\"...\"")
    return match.group(1).split()


def _load(path: pathlib.Path) -> dict:
    with path.open("rb") as fh:
        return tomllib.load(fh)


class NativeBlueprintTest(unittest.TestCase):
    def test_stage_lists_match_selection(self):
        sets = native_packages.load_native_packages(REPO_ROOT, "alpine")
        self.assertEqual(_stage_packages("BASE_PACKAGES"), sets["base"])
        self.assertEqual(_stage_packages("DESKTOP_PACKAGES"), sets["desktop"])

    def test_install_blueprint_provisions_base_group(self):
        bp = _load(INSTALL_TOML)
        self.assertEqual(bp["kind"], "install")
        native = bp["native"]
        self.assertTrue(native["repo_base"].startswith("https://"))
        self.assertTrue(native["channel"])
        self.assertTrue(native["key_name"])
        self.assertIsInstance(native["key_sha256"], str)
        stages = {s["id"]: s for s in bp["stage"]}
        self.assertIn("native-base", stages)
        self.assertEqual(stages["native-base"]["script"], "native-packages.sh")
        self.assertEqual(stages["native-base"]["requires"], ["prep-base"])

    def test_configure_blueprint_provisions_desktop_group(self):
        bp = _load(CONFIGURE_TOML)
        self.assertEqual(bp["kind"], "oobe")
        native = bp["native"]
        self.assertTrue(native["repo_base"].startswith("https://"))
        self.assertTrue(native["channel"])
        self.assertTrue(native["key_name"])
        self.assertIsInstance(native["key_sha256"], str)
        stages = {s["id"]: s for s in bp["stage"]}
        self.assertIn("native-desktop", stages)
        self.assertEqual(stages["native-desktop"]["script"], "native-packages.sh")
        self.assertEqual(stages["native-desktop"]["requires"], ["desktop"])

    def test_pack_flavor_base_no_longer_bakes_native_packages(self):
        text = (REPO_ROOT / "tools" / "pack-flavor-base.sh").read_text(
            encoding="utf-8"
        )
        self.assertNotIn("--native-repo", text)
        self.assertNotIn("install-native-packages.sh", text)


if __name__ == "__main__":
    unittest.main()
