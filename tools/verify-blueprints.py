#!/usr/bin/env python3
"""
Verify the shared desktop/login catalog against every flavor blueprint.

For each blueprints/<flavor>/configure.toml:

  * confirm the [catalog] file exists and the catalog schema is supported
  * confirm every field with `catalog = "desktop"|"login"` names a real
    catalog section and does not also carry inline options (they are replaced
    when the catalog is bound)
  * for every catalog entry and flavor, warn when neither `packages[flavor]`
    nor `native[flavor]` exists. The OOBE hides such an option, but the missing
    mapping should be implemented; the warning is intentionally non-fatal.
  * warn on missing previews, sessions, login service/binary values, unknown
    capability names, duplicate ids/labels, and unknown package flavors.

Run from anywhere:

    python3 tools/verify-blueprints.py
    python3 tools/verify-blueprints.py debian void
    python3 tools/verify-blueprints.py --strict   # warnings fail too

Exit status is 0 when only warnings are found and 1 on structural errors.
"""

from __future__ import annotations

import argparse
import sys
import tomllib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BP_ROOT = REPO_ROOT / "blueprints"
CATALOG_DEFAULT = BP_ROOT / "catalog" / "desktops.toml"

SECTIONS = ("desktop", "login")
ERRORS = 0
WARNINGS = 0


def error(msg: str) -> None:
    global ERRORS
    ERRORS += 1
    print(f"ERROR {msg}")


def warn(msg: str) -> None:
    global WARNINGS
    WARNINGS += 1
    print(f"WARN  {msg}")


def load_toml(path: Path, label: str) -> dict | None:
    try:
        with path.open("rb") as f:
            return tomllib.load(f)
    except OSError as e:
        error(f"{label}: cannot read {path}: {e}")
    except tomllib.TOMLDecodeError as e:
        error(f"{label}: invalid TOML in {path}: {e}")
    return None


def rel(path: Path) -> str:
    try:
        return str(path.relative_to(REPO_ROOT))
    except ValueError:
        return str(path)


def table_keys(value: object) -> list[str]:
    return list(value.keys()) if isinstance(value, dict) else []


def entry_packages(entry: dict, table: str) -> dict[str, list[str]]:
    value = entry.get(table)
    if not isinstance(value, dict):
        return {}
    out: dict[str, list[str]] = {}
    for flavor, packages in value.items():
        if isinstance(packages, list):
            out[flavor] = [str(p) for p in packages if str(p)]
        else:
            warn(f"catalog {entry.get('label', '?')}: [{table}.{flavor}] is not an array")
    return out


def check_catalog(catalog: dict, flavors: list[str]) -> None:
    schema = catalog.get("schema")
    if schema != 1:
        error(f"catalog: unsupported schema {schema!r} (expected 1)")

    known = set(flavors)
    for section in SECTIONS:
        entries = catalog.get(section, [])
        if not isinstance(entries, list):
            error(f"catalog: [[{section}]] is not an array of tables")
            continue

        labels: set[str] = set()
        ids: set[str] = set()
        for entry in entries:
            if not isinstance(entry, dict):
                error(f"catalog: [[{section}]] entry is not a table")
                continue
            label = entry.get("label")
            entry_id = entry.get("id")
            name = label or entry_id or "<unnamed>"

            if not label:
                error(f"catalog {section} {name}: missing label")
            elif label in labels:
                error(f"catalog {section} {name}: duplicate label")
            else:
                labels.add(label)

            if not entry_id:
                error(f"catalog {section} {name}: missing id")
            elif entry_id in ids:
                error(f"catalog {section} {name}: duplicate id {entry_id!r}")
            else:
                ids.add(entry_id)

            if not entry.get("preview"):
                warn(f"catalog {section} {name}: missing preview (selection UI metadata)")

            requires = entry.get("requires", [])
            if not isinstance(requires, list):
                warn(f"catalog {section} {name}: requires is not an array")
                requires = []

            packages = entry_packages(entry, "packages")
            native = entry_packages(entry, "native")
            fallback = entry_packages(entry, "fallback")
            for table_name, table in (
                ("packages", packages),
                ("native", native),
                ("fallback", fallback),
            ):
                for flavor in table:
                    if flavor != "default" and flavor not in known:
                        warn(
                            f"catalog {section} {name}: [{table_name}.{flavor}] "
                            "names a flavor with no configure.toml"
                        )

            if section == "desktop":
                if not entry.get("session"):
                    warn(f"catalog desktop {name}: missing session id")
            else:
                service = entry.get("service")
                binary = entry.get("binary")
                if not isinstance(service, dict) or not service:
                    warn(f"catalog login {name}: missing [service] table")
                elif "default" not in service:
                    warn(f"catalog login {name}: [service] has no default")
                if not isinstance(binary, dict) or not binary:
                    warn(f"catalog login {name}: missing [binary] table")
                elif "default" not in binary:
                    warn(f"catalog login {name}: [binary] has no default")

            for flavor in flavors:
                has_distro = bool(packages.get(flavor))
                has_native = bool(native.get(flavor))
                if not has_distro and not has_native:
                    warn(
                        f"catalog {section} {name}: no packages or native packages "
                        f"for flavor {flavor!r} (option hidden there)"
                    )


def check_blueprint(
    path: Path,
    flavor: str,
    catalog: dict,
    catalog_path: Path,
) -> None:
    cfg = load_toml(path, flavor)
    if cfg is None:
        return

    declared = cfg.get("flavor")
    if declared and declared != flavor:
        warn(f"{flavor}: configure.toml flavor is {declared!r}, directory is {flavor!r}")

    cat = cfg.get("catalog")
    if not isinstance(cat, dict) or not cat.get("file"):
        warn(f"{flavor}: no [catalog] file; desktop/login dropdowns cannot bind")
    else:
        expected = (path.parent / ".." / str(cat["file"])).resolve()
        if expected != catalog_path.resolve():
            warn(
                f"{flavor}: [catalog] file resolves to {rel(expected)}, "
                f"not {rel(catalog_path)}"
            )

    capabilities = cfg.get("capabilities", {})
    if not isinstance(capabilities, dict):
        warn(f"{flavor}: [capabilities] is not a table")
        capabilities = {}

    stages = cfg.get("stage", [])
    if not isinstance(stages, list):
        error(f"{flavor}: [[stage]] is not an array of tables")
        return

    seen_stages: set[str] = set()
    for stage in stages:
        if not isinstance(stage, dict):
            error(f"{flavor}: stage entry is not a table")
            continue
        stage_id = stage.get("id", "?")
        if stage_id in seen_stages:
            error(f"{flavor}: duplicate stage id {stage_id!r}")
        seen_stages.add(stage_id)

        fields = stage.get("field", [])
        if not isinstance(fields, list):
            error(f"{flavor}/{stage_id}: [[stage.field]] is not an array of tables")
            continue
        for field in fields:
            if not isinstance(field, dict):
                error(f"{flavor}/{stage_id}: field entry is not a table")
                continue
            section = field.get("catalog")
            if not section:
                continue
            key = field.get("key", "?")
            if section not in SECTIONS:
                error(f"{flavor}/{stage_id}.{key}: unknown catalog section {section!r}")
                continue
            if not field.get("key"):
                error(f"{flavor}/{stage_id}: catalog-bound field has no key")
            if "options" in field or "option_requires" in field:
                warn(
                    f"{flavor}/{stage_id}.{key}: options/option_requires are replaced "
                    f"by catalog {section!r}"
                )
            if not isinstance(catalog.get(section), list) or not catalog.get(section):
                error(f"{flavor}/{stage_id}.{key}: catalog has no [[{section}]] entries")
                continue

            for entry in catalog.get(section, []):
                if not isinstance(entry, dict):
                    continue
                label = entry.get("label", "?")
                for req in entry.get("requires", []) or []:
                    if req not in capabilities:
                        warn(
                            f"{flavor}: catalog {section} {label} requires {req!r}, "
                            "but configure.toml does not declare that capability"
                        )


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("flavors", nargs="*", help="limit to these flavor directories")
    ap.add_argument(
        "--strict",
        action="store_true",
        help="treat warnings as failures (default: warnings only)",
    )
    ap.add_argument(
        "--catalog",
        default=str(CATALOG_DEFAULT),
        help="catalog path (default: blueprints/catalog/desktops.toml)",
    )
    args = ap.parse_args()

    if not BP_ROOT.is_dir():
        print(f"verify-blueprints: no blueprints directory at {BP_ROOT}", file=sys.stderr)
        return 1

    catalog_path = Path(args.catalog).resolve()
    catalog = load_toml(catalog_path, "catalog")
    if catalog is None:
        return 1

    all_flavors = sorted(
        p.parent.name for p in BP_ROOT.glob("*/configure.toml") if p.is_file()
    )
    if args.flavors:
        unknown = sorted(set(args.flavors) - set(all_flavors))
        if unknown:
            print(
                f"verify-blueprints: unknown flavor(s): {', '.join(unknown)}",
                file=sys.stderr,
            )
            return 1
        flavors = [f for f in all_flavors if f in set(args.flavors)]
    else:
        flavors = all_flavors

    if not flavors:
        print("verify-blueprints: no configure.toml files found", file=sys.stderr)
        return 1

    print(
        f"verify-blueprints: {len(flavors)} flavor(s), "
        f"{len(catalog.get('desktop', []))} desktop(s), "
        f"{len(catalog.get('login', []))} login(s)"
    )
    check_catalog(catalog, flavors)
    for flavor in flavors:
        check_blueprint(
            BP_ROOT / flavor / "configure.toml",
            flavor,
            catalog,
            catalog_path,
        )

    print(f"verify-blueprints: {ERRORS} error(s), {WARNINGS} warning(s)")
    if ERRORS:
        return 1
    if args.strict and WARNINGS:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
