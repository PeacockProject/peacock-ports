#!/usr/bin/env python3
"""Resolve native package dependencies through a flavor's alias table.

`flavors/<flavor>/aliases.toml` carries two independent maps:

  [aliases]  build-time dependencies (Arch canonical name -> flavor package)
  [native]   runtime dependencies of packages built for that flavor

The `[native]` table lets a native spec keep the port's canonical dependency
names (the same Arch-shaped names used by `[build].dependencies_openrc` in a
port manifest) instead of copying a per-distro list into every spec. The
producer resolves the names just before it writes the PKGBUILD/APKBUILD.

Value semantics:

  "name"          -> replace with `name`
  "name1 name2"   -> expand to multiple packages
  ""              -> drop the dependency (no equivalent / provided by another
                     dependency on this flavor)

Unknown names pass through unchanged. A missing `[native]` table is an
identity map; the flavor's `aliases.toml` may exist for build deps only.
"""

from __future__ import annotations

from pathlib import Path
import tomllib

__all__ = ["load_native_map", "resolve_native_deps"]


def load_native_map(repo_root: Path | str, flavor: str) -> dict[str, str]:
    """Return the `[native]` map for *flavor*.

    A missing aliases.toml or a file without a `[native]` table returns an
    empty map, which makes resolution an identity operation.
    """
    path = Path(repo_root) / "flavors" / flavor / "aliases.toml"
    if not path.is_file():
        return {}
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    table = data.get("native") or {}
    if not isinstance(table, dict):
        raise ValueError(f"{path}: [native] must be a table")
    for key, value in table.items():
        if not isinstance(key, str) or not isinstance(value, str):
            raise ValueError(
                f"{path}: [native] entries must be strings, got {key!r} = {value!r}"
            )
    return table


def resolve_native_deps(deps, table: dict[str, str]) -> list[str]:
    """Resolve *deps* through *table* using the semantics above."""
    out: list[str] = []
    for dep in deps:
        if dep in table:
            value = table[dep].strip()
            if not value:
                # Explicitly dropped: the flavor has no equivalent package,
                # or another dependency already provides it.
                continue
            out.extend(value.split())
            continue
        out.append(dep)
    return out
