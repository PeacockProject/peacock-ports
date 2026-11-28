#!/usr/bin/env python3
"""
Phase 1 schema and install-path verification.

For every package.toml under base/, device/, and compat/:

  1. Parses it with Python's stdlib tomllib (3.11+).
  2. Confirms presence and validity of [install].layout.
  3. Confirms [install].prefix matches the layout's install root.
  4. Scans [build].script and the port's *.sh files for explicit
     $pkgdir/<top-level> paths, plus [install].files, and rejects
     top-level paths that do not belong to the layout.

layout=system stages a full root tree (usr/, etc/, boot/, ...) and
feather overlays it at / (or --root). The retired /peacock tree is not
a valid top-level path for any layout.

Exits 0 if all manifests are valid; non-zero otherwise.

Run from the repo root:

    python3 tools/phase1-verify.py
"""

from __future__ import annotations

import re
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

VALID_LAYOUTS = {"system", "app", "compat", "meta"}

# The FHS root tree. A system-layout stage mirrors this at the root.
FHS_TOP_LEVEL = {
    "bin",
    "boot",
    "dev",
    "etc",
    "home",
    "lib",
    "lib64",
    "media",
    "mnt",
    "opt",
    "proc",
    "root",
    "run",
    "sbin",
    "srv",
    "sys",
    "tmp",
    "usr",
    "var",
}

# Peacock-owned base trees that a system package may populate.
SYSTEM_TOP_LEVEL = FHS_TOP_LEVEL | {"apps", "compat", "data"}

# app/compat stages hold the tree below their prefix. They are normally
# FHS-shaped; an app may also carry a data/ directory, and the compat
# skeleton stages the absolute /compat/<runtime> prefix.
APP_TOP_LEVEL = FHS_TOP_LEVEL | {"data"}
COMPAT_TOP_LEVEL = FHS_TOP_LEVEL | {"compat"}

LAYOUT_TOP_LEVEL = {
    "system": SYSTEM_TOP_LEVEL,
    "app": APP_TOP_LEVEL,
    "compat": COMPAT_TOP_LEVEL,
    "meta": set(),
}

PKGDIR_RE = re.compile(r"\$\{?pkgdir\}?/([A-Za-z0-9_.@+-]+)")


def find_manifests() -> list[Path]:
    return sorted(
        list((REPO_ROOT / "base").glob("*/package.toml"))
        + list((REPO_ROOT / "device").glob("*/package.toml"))
        + list((REPO_ROOT / "compat").glob("*/package.toml"))
    )


def check_prefix(rel: Path, data: dict, failures: list[str]) -> None:
    install = data["install"]
    layout = install["layout"]
    prefix = install.get("prefix", "")
    pkg = data.get("package", {})
    name = pkg.get("name", "")

    if not isinstance(prefix, str):
        failures.append(f"{rel}: [install].prefix must be a string")
        return

    if layout == "system":
        # System packages stage the full root tree; feather overlays it at /.
        if prefix not in ("", "/"):
            failures.append(
                f"{rel}: layout=system must not set prefix={prefix!r} "
                "(stage the full root tree; the install root is /)"
            )
    elif layout == "app":
        if prefix and not prefix.startswith("/apps/"):
            failures.append(
                f"{rel}: layout=app prefix={prefix!r} is outside /apps/ "
                f"(expected /apps/{name or '<name>'})"
            )
    elif layout == "compat":
        if prefix and not prefix.startswith("/compat/"):
            failures.append(
                f"{rel}: layout=compat prefix={prefix!r} is outside /compat/"
            )


def iter_source_text(manifest: Path, data: dict):
    script = data.get("build", {}).get("script")
    if isinstance(script, str):
        yield f"{manifest} [build].script", script
    for sh in sorted(manifest.parent.glob("*.sh")):
        try:
            yield str(sh), sh.read_text(errors="replace")
        except OSError as exc:
            yield str(sh), ""
            print(f"warning: cannot read {sh}: {exc}", file=sys.stderr)


def scan_tops(text: str) -> set[str]:
    tops: set[str] = set()
    for line in text.splitlines():
        # Skip whole-line shell/TOML comments so historical paths in prose
        # do not trip the check.
        if line.lstrip().startswith("#"):
            continue
        tops.update(m.group(1) for m in PKGDIR_RE.finditer(line))
    return tops


def check_install_paths(rel: Path, manifest: Path, data: dict, failures: list[str]) -> None:
    install = data["install"]
    layout = install["layout"]
    allowed = LAYOUT_TOP_LEVEL[layout]

    found: dict[str, str] = {}
    for source, text in iter_source_text(manifest, data):
        for top in scan_tops(text):
            found.setdefault(top, source)

    files = install.get("files")
    if files is not None:
        if not isinstance(files, list) or not all(isinstance(f, str) for f in files):
            failures.append(f"{rel}: [install].files must be an array of strings")
        else:
            for entry in files:
                if not entry or entry.startswith("/"):
                    failures.append(
                        f"{rel}: [install].files entry {entry!r} must be relative"
                    )
                    continue
                found.setdefault(entry.split("/", 1)[0], f"{rel} [install].files")

    if layout == "meta" and found:
        failures.append(
            f"{rel}: layout=meta must not install files "
            f"(found {', '.join(sorted(found))})"
        )
        return

    for top in sorted(found):
        if top == "peacock":
            failures.append(
                f"{rel}: installs under /peacock, which was retired; "
                f"use layout=system and install at the final path"
            )
        elif top not in allowed:
            failures.append(
                f"{rel}: unexpected top-level install path '$pkgdir/{top}' "
                f"for layout={layout} (source: {found[top]})"
            )


def main() -> int:
    manifests = find_manifests()
    failures: list[str] = []
    parsed = 0
    for m in manifests:
        rel = m.relative_to(REPO_ROOT)
        try:
            with m.open("rb") as fh:
                data = tomllib.load(fh)
        except tomllib.TOMLDecodeError as exc:
            failures.append(f"{rel}: TOML parse error: {exc}")
            continue
        parsed += 1
        install = data.get("install")
        if not isinstance(install, dict):
            failures.append(f"{rel}: missing [install] table")
            continue
        layout = install.get("layout")
        if layout not in VALID_LAYOUTS:
            failures.append(
                f"{rel}: [install].layout = {layout!r}, expected one of {sorted(VALID_LAYOUTS)}"
            )
            continue
        check_prefix(rel, data, failures)
        check_install_paths(rel, m, data, failures)

    print(f"parsed {parsed}/{len(manifests)} manifest(s) cleanly")
    if failures:
        print(f"\n{len(failures)} failure(s):")
        for f in failures:
            print(f"  - {f}")
        return 1
    print(
        f"all {len(manifests)} manifest(s) have valid layout, prefix, "
        "and top-level install paths"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
