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
  5. Confirms [package].libc is absent (default glibc) or one of
     glibc/musl, and rejects retired binary repacks under base/.
  6. Validates toolchains.toml is libc-keyed, has glibc/musl triples
     for the supported arches, and names no retired distro packages.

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
VALID_LIBCS = {"glibc", "musl"}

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

TARGET_ARCHES = {"aarch64", "armv7h", "x86_64"}
BUILD_MODES = {"native", "cross"}

# Package names that belonged to the retired distro-flavor toolchain
# matrix. A PeacockOS toolchain entry is a normal package from the
# per-arch repo.
RETIRED_TOOLCHAIN_PACKAGES = {
    "base-devel",
    "build-essential",
    "build-base",
}


def find_manifests() -> list[Path]:
    return sorted(
        list((REPO_ROOT / "base").glob("*/package.toml"))
        + list((REPO_ROOT / "device").glob("*/package.toml"))
        + list((REPO_ROOT / "compat").glob("*/package.toml"))
    )


def check_package_schema(rel: Path, data: dict, failures: list[str]) -> None:
    """Validate the Phase 1 package identity fields.

    libc is the only build axis: absent means glibc, and only glibc/musl
    are accepted. Distro-package binary repacks are retired for base
    ports; build dependencies are normal PeacockOS source ports.
    """
    pkg = data.get("package", {})
    if not isinstance(pkg, dict):
        failures.append(f"{rel}: [package] must be a table")
        return

    libc = pkg.get("libc", "glibc")
    if not isinstance(libc, str) or libc not in VALID_LIBCS:
        failures.append(
            f"{rel}: [package].libc = {libc!r}, expected one of {sorted(VALID_LIBCS)} "
            "(absent defaults to glibc)"
        )

    if rel.parts[0] == "base":
        build = data.get("build", {})
        if isinstance(build, dict) and build.get("type") == "binary":
            failures.append(
                f"{rel}: [build].type = \"binary\" is retired for base ports; "
                "build from source and name normal PeacockOS packages in build_deps"
            )


def check_toolchains(failures: list[str], declared_caps: dict[str, set[str]]) -> None:
    """Validate the libc-keyed toolchain contract.

    The file is data, not a port manifest, but it is part of the Phase 1
    schema: a stale distro key or an unknown capability id must fail the
    lint instead of surfacing at build time.
    """
    rel = Path("toolchains.toml")
    try:
        data = tomllib.loads((REPO_ROOT / rel).read_text())
    except OSError as exc:
        failures.append(f"{rel}: cannot read: {exc}")
        return
    except tomllib.TOMLDecodeError as exc:
        failures.append(f"{rel}: TOML parse error: {exc}")
        return

    for legacy in ("capabilities", "debarch"):
        if legacy in data:
            failures.append(
                f"{rel}: [{legacy}] is retired; use [libc.<libc>.<mode>.<capability>]"
            )

    triples = data.get("triples")
    if not isinstance(triples, dict):
        failures.append(f"{rel}: missing [triples] table")
    else:
        for libc in sorted(VALID_LIBCS):
            table = triples.get(libc)
            if not isinstance(table, dict):
                failures.append(f"{rel}: missing [triples.{libc}] table")
                continue
            for arch in sorted(TARGET_ARCHES):
                triple = table.get(arch)
                if not isinstance(triple, str) or not triple.strip():
                    failures.append(
                        f"{rel}: [triples.{libc}].{arch} must be a non-empty string"
                    )

    libc_root = data.get("libc")
    if not isinstance(libc_root, dict):
        failures.append(f"{rel}: missing [libc] table")
        return

    for libc in sorted(VALID_LIBCS):
        modes = libc_root.get(libc)
        if not isinstance(modes, dict):
            failures.append(f"{rel}: missing [libc.{libc}] table")
            continue
        for mode in sorted(BUILD_MODES):
            cells = modes.get(mode)
            if not isinstance(cells, dict):
                failures.append(f"{rel}: missing [libc.{libc}.{mode}] table")
                continue
            for cap, cell in sorted(cells.items()):
                where = f"[libc.{libc}.{mode}.{cap}]"
                if not isinstance(cell, dict):
                    failures.append(f"{rel}: {where} must be a table")
                    continue
                unknown = set(cell) - {"packages", "unsupported"}
                if unknown:
                    failures.append(
                        f"{rel}: {where} has unknown key(s) {', '.join(sorted(unknown))}"
                    )
                packages = cell.get("packages")
                unsupported = cell.get("unsupported")
                if packages is not None and unsupported is not None:
                    failures.append(
                        f"{rel}: {where} must set either packages or unsupported, not both"
                    )
                    continue
                if unsupported is not None:
                    if not isinstance(unsupported, str) or not unsupported.strip():
                        failures.append(
                            f"{rel}: {where}.unsupported must be a non-empty string"
                        )
                    continue
                if not isinstance(packages, list) or not packages:
                    failures.append(
                        f"{rel}: {where} needs a non-empty packages array or unsupported"
                    )
                    continue
                for pkg in packages:
                    if not isinstance(pkg, str) or not pkg.strip():
                        failures.append(
                            f"{rel}: {where}.packages entries must be non-empty strings"
                        )
                        continue
                    if "{debarch}" in pkg:
                        failures.append(
                            f"{rel}: {where} uses retired token {{debarch}} in {pkg!r}"
                        )
                    if (
                        pkg in RETIRED_TOOLCHAIN_PACKAGES
                        or pkg.startswith("crossbuild-essential-")
                    ):
                        failures.append(
                            f"{rel}: {where} names retired distro package {pkg!r}"
                        )

        for cap in sorted(declared_caps.get(libc, set())):
            present = any(
                isinstance(modes.get(mode), dict) and cap in modes[mode]
                for mode in BUILD_MODES
            )
            if not present:
                failures.append(
                    f"{rel}: capability {cap!r} is declared by a {libc} port "
                    f"but missing from [libc.{libc}]"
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
    declared_caps: dict[str, set[str]] = {libc: set() for libc in VALID_LIBCS}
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
        check_package_schema(rel, data, failures)
        pkg = data.get("package", {})
        build = data.get("build", {})
        if isinstance(pkg, dict) and isinstance(build, dict):
            libc = pkg.get("libc", "glibc")
            caps = build.get("capabilities", [])
            if libc in VALID_LIBCS and isinstance(caps, list):
                declared_caps[libc].update(c for c in caps if isinstance(c, str))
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

    check_toolchains(failures, declared_caps)

    print(f"parsed {parsed}/{len(manifests)} manifest(s) cleanly")
    if failures:
        print(f"\n{len(failures)} failure(s):")
        for f in failures:
            print(f"  - {f}")
        return 1
    print(
        f"all {len(manifests)} manifest(s) have valid layout, prefix, libc, "
        "and top-level install paths; toolchains.toml is libc-keyed"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
