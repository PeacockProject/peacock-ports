#!/usr/bin/env python3
"""Unit tests for tools/native_packages.py.

Run from the peacock-ports root:

    python3 tests/native_packages_test.py
"""

from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "tools"))

import native_packages  # noqa: E402


class LoadNativePackagesTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write_selection(self, flavor: str, text: str) -> pathlib.Path:
        path = self.root / "flavors" / flavor / "native-packages.toml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def test_missing_file_is_empty(self):
        self.assertEqual(
            native_packages.load_native_packages(self.root, "alpine"),
            {"base": [], "desktop": []},
        )

    def test_loads_groups(self):
        self.write_selection(
            "alpine",
            '[packages]\n'
            'base = ["peacock-branding"]\n'
            'desktop = ["peacock-sddm-theme-peacock-phone"]\n',
        )
        self.assertEqual(
            native_packages.load_native_packages(self.root, "alpine"),
            {
                "base": ["peacock-branding"],
                "desktop": ["peacock-sddm-theme-peacock-phone"],
            },
        )

    def test_missing_group_defaults_to_empty(self):
        self.write_selection("alpine", '[packages]\nbase = ["peacock-branding"]\n')
        self.assertEqual(
            native_packages.load_native_packages(self.root, "alpine"),
            {"base": ["peacock-branding"], "desktop": []},
        )

    def test_empty_packages_table(self):
        self.write_selection("alpine", "[packages]\n")
        self.assertEqual(
            native_packages.load_native_packages(self.root, "alpine"),
            {"base": [], "desktop": []},
        )

    def test_rejects_non_table_packages(self):
        self.write_selection("alpine", 'packages = ["peacock-branding"]\n')
        with self.assertRaisesRegex(ValueError, r"\[packages\] must be a table"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_unknown_top_level_key(self):
        self.write_selection("alpine", 'package = ["peacock-branding"]\n')
        with self.assertRaisesRegex(ValueError, "unknown top-level key"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_unknown_group(self):
        self.write_selection(
            "alpine", '[packages]\ndestkop = ["peacock-branding"]\n'
        )
        with self.assertRaisesRegex(ValueError, "unknown package group"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_non_list_group(self):
        self.write_selection("alpine", '[packages]\nbase = "peacock-branding"\n')
        with self.assertRaisesRegex(ValueError, "must be an array of strings"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_non_string_name(self):
        self.write_selection("alpine", "[packages]\nbase = [1]\n")
        with self.assertRaisesRegex(ValueError, "must be an array of strings"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_invalid_name(self):
        self.write_selection("alpine", '[packages]\nbase = ["sddm"]\n')
        with self.assertRaisesRegex(ValueError, "expected peacock-<name>"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_duplicate_across_groups(self):
        self.write_selection(
            "alpine",
            '[packages]\n'
            'base = ["peacock-branding"]\n'
            'desktop = ["peacock-branding"]\n',
        )
        with self.assertRaisesRegex(ValueError, "appears in both"):
            native_packages.load_native_packages(self.root, "alpine")

    def test_rejects_invalid_flavor(self):
        with self.assertRaisesRegex(ValueError, "invalid flavor name"):
            native_packages.load_native_packages(self.root, "../alpine")

    def test_selected_packages(self):
        sets = {"base": ["peacock-a"], "desktop": ["peacock-b"]}
        self.assertEqual(native_packages.selected_packages(sets, "base"), ["peacock-a"])
        self.assertEqual(
            native_packages.selected_packages(sets, "desktop"), ["peacock-b"]
        )
        self.assertEqual(
            native_packages.selected_packages(sets, "all"),
            ["peacock-a", "peacock-b"],
        )
        with self.assertRaisesRegex(ValueError, "unknown package group"):
            native_packages.selected_packages(sets, "other")


class CheckSelectionTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, rel: str, text: str) -> pathlib.Path:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def test_valid_selection(self):
        self.write(
            "flavors/alpine/native-packages.toml",
            '[packages]\ndesktop = ["peacock-theme"]\n',
        )
        self.write(
            "native/alpine/peacock-theme.toml",
            '[package]\nname = "peacock-theme"\n',
        )
        self.assertEqual(native_packages.check_all(self.root), [])

    def test_missing_spec_is_reported(self):
        self.write(
            "flavors/alpine/native-packages.toml",
            '[packages]\nbase = ["peacock-missing"]\n',
        )
        errors = native_packages.check_all(self.root)
        self.assertEqual(len(errors), 1)
        self.assertIn("peacock-missing", errors[0])
        self.assertIn("is missing", errors[0])

    def test_spec_name_mismatch_is_reported(self):
        self.write(
            "flavors/alpine/native-packages.toml",
            '[packages]\nbase = ["peacock-theme"]\n',
        )
        self.write(
            "native/alpine/peacock-theme.toml",
            '[package]\nname = "peacock-other"\n',
        )
        errors = native_packages.check_all(self.root)
        self.assertEqual(len(errors), 1)
        self.assertIn("expected 'peacock-theme'", errors[0])


class RealTreeTest(unittest.TestCase):
    def test_alpine_selects_theme_for_desktop(self):
        sets = native_packages.load_native_packages(REPO_ROOT, "alpine")
        self.assertEqual(sets["base"], [])
        self.assertEqual(sets["desktop"], ["peacock-sddm-theme-peacock-phone"])

    def test_every_selection_links_to_a_spec(self):
        self.assertEqual(native_packages.check_all(REPO_ROOT), [])


if __name__ == "__main__":
    unittest.main()
