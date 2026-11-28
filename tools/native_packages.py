#!/usr/bin/env python3
"""Load and validate per-flavor native L2 package selections.

A flavor selects native packages in ``flavors/<flavor>/native-packages.toml``:

    [packages]
    base = ["peacock-branding"]
    desktop = ["peacock-sddm-theme-peacock-phone"]

``base`` packages are installed whenever the flavor rootfs is assembled.
``desktop`` packages are installed only when a desktop/login manager is
selected. The split matters because a desktop package may pull a heavy
dependency (the SDDM theme pulls SDDM/Qt) that a console-only install should
not get.

This file is only a selection. It does not build, sign, or publish anything;
``tools/install-native-packages.sh`` consumes it and installs the named
packages through the flavor's own package manager. Native dependency-name
translation lives in the same flavor's ``aliases.toml`` ``[native]`` table.

CLI:

    python3 tools/native_packages.py --flavor alpine --group desktop
    python3 tools/native_packages.py --flavor alpine --group all --format json
    python3 tools/native_packages.py --check
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tomllib
from pathlib import Path

__all__ = [
    "VALID_GROUPS",
    "check_all",
    "check_selection",
    "load_native_packages",
    "selected_packages",
    "selection_path",
]

VALID_GROUPS = ("base", "desktop")

# Flavor ids are directory names; reject anything that could escape flavors/.
FLAVOR_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")

# Native package names follow the producers' rule: peacock-<name>.
PACKAGE_RE = re.compile(r"^peacock-[a-z0-9][a-z0-9+._-]*$")

SELECTION_FILE = "native-packages.toml"


def selection_path(repo_root: Path | str, flavor: str) -> Path:
    """Return the selection file for *flavor*.

    A missing file is not an error; the loader treats it as an empty
    selection so a new flavor can exist before it has native packages.
    """
    if not FLAVOR_RE.fullmatch(flavor):
        raise ValueError(f"invalid flavor name: {flavor!r}")
    return Path(repo_root) / "flavors" / flavor / SELECTION_FILE


def _empty() -> dict[str, list[str]]:
    return {group: [] for group in VALID_GROUPS}


def load_native_packages(
    repo_root: Path | str, flavor: str
) -> dict[str, list[str]]:
    """Return ``{group: [package, ...]}`` for *flavor*.

    Missing file -> empty groups. Malformed files and unknown groups raise
    ``ValueError`` so CI catches typos instead of silently installing nothing.
    """
    path = selection_path(repo_root, flavor)
    if not path.is_file():
        return _empty()

    try:
        data = tomllib.loads(path.read_text(encoding="utf-8"))
    except tomllib.TOMLDecodeError as exc:
        raise ValueError(f"{path}: TOML parse error: {exc}") from exc

    unknown_top = set(data) - {"packages"}
    if unknown_top:
        raise ValueError(
            f"{path}: unknown top-level key(s): {', '.join(sorted(unknown_top))} "
            "(only [packages] is defined)"
        )

    packages = data.get("packages", {})
    if not isinstance(packages, dict):
        raise ValueError(f"{path}: [packages] must be a table")

    unknown_groups = set(packages) - set(VALID_GROUPS)
    if unknown_groups:
        raise ValueError(
            f"{path}: unknown package group(s): {', '.join(sorted(unknown_groups))} "
            f"(valid: {', '.join(VALID_GROUPS)})"
        )

    out = _empty()
    owner: dict[str, str] = {}
    for group in VALID_GROUPS:
        values = packages.get(group, [])
        if not isinstance(values, list) or not all(
            isinstance(name, str) for name in values
        ):
            raise ValueError(f"{path}: [packages].{group} must be an array of strings")
        for name in values:
            if not PACKAGE_RE.fullmatch(name):
                raise ValueError(
                    f"{path}: [packages].{group} entry {name!r} is not a "
                    "native package name (expected peacock-<name>)"
                )
            if name in owner:
                raise ValueError(
                    f"{path}: package {name!r} appears in both "
                    f"[packages].{owner[name]} and [packages].{group}"
                )
            owner[name] = group
            out[group].append(name)
    return out


def selected_packages(sets: dict[str, list[str]], group: str) -> list[str]:
    """Return the packages selected for *group* (``all`` = every group)."""
    if group == "all":
        out: list[str] = []
        for name in VALID_GROUPS:
            out.extend(sets.get(name, []))
        return out
    if group not in VALID_GROUPS:
        raise ValueError(
            f"unknown package group: {group!r} (valid: {', '.join(VALID_GROUPS)}, all)"
        )
    return list(sets.get(group, []))


def check_selection(repo_root: Path | str, flavor: str) -> list[str]:
    """Validate one flavor's selection and its link to native specs.

    Returns a list of human-readable errors (empty = valid).
    """
    repo_root = Path(repo_root)
    errors: list[str] = []
    try:
        sets = load_native_packages(repo_root, flavor)
    except ValueError as exc:
        return [str(exc)]

    for group in VALID_GROUPS:
        for name in sets[group]:
            spec = repo_root / "native" / flavor / f"{name}.toml"
            if not spec.is_file():
                errors.append(
                    f"{selection_path(repo_root, flavor)}: [packages].{group} "
                    f"selects {name!r}, but {spec.relative_to(repo_root)} is missing"
                )
                continue
            try:
                data = tomllib.loads(spec.read_text(encoding="utf-8"))
            except tomllib.TOMLDecodeError as exc:
                errors.append(f"{spec.relative_to(repo_root)}: TOML parse error: {exc}")
                continue
            spec_name = data.get("package", {}).get("name")
            if spec_name != name:
                errors.append(
                    f"{spec.relative_to(repo_root)}: [package].name is "
                    f"{spec_name!r}, expected {name!r}"
                )
    return errors


def check_all(repo_root: Path | str) -> list[str]:
    """Validate every ``flavors/*/native-packages.toml`` in the tree."""
    repo_root = Path(repo_root)
    errors: list[str] = []
    for path in sorted((repo_root / "flavors").glob(f"*/{SELECTION_FILE}")):
        errors.extend(check_selection(repo_root, path.parent.name))
    return errors


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Read the per-flavor native L2 package selection."
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="peacock-ports root (default: the parent of this script's directory)",
    )
    parser.add_argument("--flavor", help="flavor id (e.g. alpine)")
    parser.add_argument(
        "--group",
        choices=VALID_GROUPS + ("all",),
        default="base",
        help="package group to print (default: base)",
    )
    parser.add_argument(
        "--format",
        choices=("lines", "json"),
        default="lines",
        help="output format (default: lines)",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="validate every flavor selection and exit",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_parser().parse_args(argv)
    repo_root = args.repo_root.resolve()

    if args.check:
        errors = check_all(repo_root)
        if errors:
            for error in errors:
                print(f"error: {error}", file=sys.stderr)
            return 1
        print(f"OK: native package selections valid under {repo_root / 'flavors'}")
        return 0

    if not args.flavor:
        print("error: --flavor is required unless --check is used", file=sys.stderr)
        return 2
    try:
        sets = load_native_packages(repo_root, args.flavor)
        packages = selected_packages(sets, args.group)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.format == "json":
        print(json.dumps(packages))
    else:
        for name in packages:
            print(name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
