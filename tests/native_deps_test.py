#!/usr/bin/env python3
"""Unit tests for tools/native_deps.py.

Run from the peacock-ports root:

    python3 tests/native_deps_test.py
"""

from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "tools"))

import native_deps  # noqa: E402


class ResolveNativeDepsTest(unittest.TestCase):
    def test_identity_when_table_is_empty(self):
        self.assertEqual(
            native_deps.resolve_native_deps(["openrc", "xorg-xinput"], {}),
            ["openrc", "xorg-xinput"],
        )

    def test_single_target_rewrite(self):
        self.assertEqual(
            native_deps.resolve_native_deps(
                ["xorg-xinput"], {"xorg-xinput": "xinput"}
            ),
            ["xinput"],
        )

    def test_multi_target_expansion(self):
        self.assertEqual(
            native_deps.resolve_native_deps(
                ["gcc-libs"], {"gcc-libs": "libgcc libstdc++"}
            ),
            ["libgcc", "libstdc++"],
        )

    def test_empty_value_drops_dependency(self):
        self.assertEqual(
            native_deps.resolve_native_deps(
                ["sysvinit-tools", "openrc"], {"sysvinit-tools": ""}
            ),
            ["openrc"],
        )

    def test_whitespace_value_drops_dependency(self):
        self.assertEqual(
            native_deps.resolve_native_deps(["sysvinit-tools"], {"sysvinit-tools": "  "}),
            [],
        )

    def test_unknown_names_pass_through(self):
        self.assertEqual(
            native_deps.resolve_native_deps(
                ["peacock-theme", "xorg-xinput"],
                {"xorg-xinput": "xinput"},
            ),
            ["peacock-theme", "xinput"],
        )

    def test_input_is_not_mutated(self):
        deps = ["xorg-xinput"]
        native_deps.resolve_native_deps(deps, {"xorg-xinput": "xinput"})
        self.assertEqual(deps, ["xorg-xinput"])


class LoadNativeMapTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, flavor: str, text: str) -> None:
        path = self.root / "flavors" / flavor / "aliases.toml"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_missing_file_is_identity(self):
        self.assertEqual(native_deps.load_native_map(self.root, "alpine"), {})

    def test_missing_native_table_is_identity(self):
        self.write("alpine", '[aliases]\n"base-devel" = "build-base"\n')
        self.assertEqual(native_deps.load_native_map(self.root, "alpine"), {})

    def test_native_table_loads(self):
        self.write(
            "alpine",
            '[aliases]\n"base-devel" = "build-base"\n\n'
            '[native]\n"xorg-xinput" = "xinput"\n',
        )
        self.assertEqual(
            native_deps.load_native_map(self.root, "alpine"),
            {"xorg-xinput": "xinput"},
        )

    def test_non_table_native_rejected(self):
        self.write("alpine", 'native = "nope"\n')
        with self.assertRaises(ValueError):
            native_deps.load_native_map(self.root, "alpine")

    def test_non_string_native_value_rejected(self):
        self.write("alpine", "[native]\n\"xorg-xinput\" = 1\n")
        with self.assertRaises(ValueError):
            native_deps.load_native_map(self.root, "alpine")


if __name__ == "__main__":
    unittest.main()
