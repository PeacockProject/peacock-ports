#!/usr/bin/env python3
"""Discover and build device packages, kernels and recovery/boot images through pkgd.

The GitHub workflow checks out peacock-ports at the pushed commit, then runs::

    tools/image-ci.py --since "$BEFORE" --ref "$GITHUB_SHA"

The helper:

1. discovers device, kernel, PRP and MinKernel ports and the
   target architecture from ``device/<device>/device.toml``;
2. filters to images affected by the push, collects host tools recursively
   through ``build_dep_packages``, and checks the live x86_64 index;
3. asks pkgd to build missing or changed tools and changed PRP payloads;
4. dispatches the image packages with the pushed commit pinned as ``ref`` and
   waits for every job to finish.

Only the pkgd API is used; no build runs on the GitHub runner.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shlex
import subprocess
import sys
import time
import tomllib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path

PORTS = Path(__file__).resolve().parents[1]
DEFAULT_BASE_URL = os.environ.get("PKGD_URL", "https://genmirror.peacockos.org")
DEFAULT_TIMEOUT = 5 * 60 * 60
DEFAULT_POLL = 20.0
IMAGE_PREFIXES = ("prp-", "minkernel-")
SUPPORTED_ARCHES = {"aarch64", "x86_64"}
# All image builds execute in the worker's x86_64 sandbox rootfs. Tools that
# execute during those builds come from this repo, even when the image itself
# targets aarch64.
HOST_ARCH = "x86_64"


class CiError(Exception):
    pass


@dataclass(frozen=True)
class Target:
    package: str
    port: Path
    device: str
    arch: str
    kind: str

    @property
    def priority(self) -> int:
        return {"kernel": 0, "device": 2}.get(self.kind, 1)

    @property
    def label(self) -> str:
        return f"{self.kind}/{self.device} ({self.arch})"


def host_arch() -> str:
    machine = platform.machine().lower()
    if machine in ("x86_64", "amd64"):
        return "x86_64"
    if machine in ("aarch64", "arm64"):
        return "aarch64"
    raise CiError(f"unsupported CI host architecture: {machine or 'unknown'}")


def load_toml(path: Path) -> dict:
    try:
        with path.open("rb") as fh:
            return tomllib.load(fh)
    except OSError as exc:
        raise CiError(f"cannot read {path}: {exc}") from exc
    except tomllib.TOMLDecodeError as exc:
        raise CiError(f"invalid TOML in {path}: {exc}") from exc


def find_device_arch(ports_root: Path, device: str) -> str:
    path = ports_root / "device" / device / "device.toml"
    data = load_toml(path)
    arch = (data.get("device") or {}).get("architecture")
    if not isinstance(arch, str) or not arch:
        raise CiError(f"{path} has no [device].architecture")
    return arch


def discover_targets(
    ports_root: Path = PORTS, *, include_ports: bool = False
) -> tuple[list[Target], list[str]]:
    """Manual builds default to images. Pushes also publish changed device and kernel ports."""
    targets: list[Target] = []
    skipped: list[str] = []
    device_root = ports_root / "device"
    for port in sorted(p for p in device_root.iterdir() if p.is_dir()):
        manifest_path = port / "package.toml"
        if not manifest_path.is_file():
            continue
        manifest = load_toml(manifest_path)
        name = (manifest.get("package") or {}).get("name")
        if not isinstance(name, str):
            continue
        prefix = next((p for p in IMAGE_PREFIXES if name.startswith(p)), None)
        if prefix:
            device = name[len(prefix):]
            kind = "mk" if prefix == "minkernel-" else "prp"
        elif include_ports and name.startswith("linux-"):
            device = name.removeprefix("linux-")
            kind = "kernel"
        elif include_ports and (port / "device.toml").is_file():
            device = port.name
            kind = "device"
        else:
            continue
        if not device:
            continue
        arch = None
        if kind == "kernel" and not (device_root / device / "device.toml").is_file():
            arch = manifest.get("build", {}).get("target_arch")
        if not arch:
            arch = find_device_arch(ports_root, device)
        if arch not in SUPPORTED_ARCHES:
            skipped.append(
                f"{name}: targets {arch}; "
                "the worker has no provisioned rootfs/repo for that arch"
            )
            continue
        targets.append(Target(name, port, device, arch, kind))
    targets.sort(key=lambda t: t.priority)
    return targets, skipped


def load_catalog(ports_root: Path = PORTS) -> dict[str, Path]:
    catalog: dict[str, Path] = {}
    for category in sorted(p for p in ports_root.iterdir() if p.is_dir()):
        if category.name.startswith("."):
            continue
        for port in sorted(p for p in category.iterdir() if p.is_dir()):
            manifest_path = port / "package.toml"
            if not manifest_path.is_file():
                continue
            manifest = load_toml(manifest_path)
            name = (manifest.get("package") or {}).get("name")
            if isinstance(name, str) and name:
                catalog[name] = port
    return catalog


def resolve_port(catalog: dict[str, Path], package: str) -> str | None:
    """Match a package name to a port, including ``<parent>-prp`` subpackages."""
    if package in catalog:
        return package
    if package.endswith("-prp") and package[:-4] in catalog:
        return package[:-4]
    return None


class ToolResolver:
    def __init__(self, ports_root: Path = PORTS) -> None:
        self.ports_root = ports_root
        self.catalog = load_catalog(ports_root)
        self.toolchains = load_toml(ports_root / "toolchains.toml")

    def manifest(self, name: str) -> dict:
        return load_toml(self.catalog[name] / "package.toml")

    def capability_packages(self, manifest: dict, default_arch: str) -> set[str]:
        package = manifest.get("package") or {}
        build = manifest.get("build") or {}
        target_arch = build.get("target_arch") or default_arch
        libc = package.get("libc", "glibc")
        mode = "native" if target_arch == HOST_ARCH else "cross"
        table = (
            (self.toolchains.get("libc") or {})
            .get(libc, {})
            .get(mode, {})
        )
        out: set[str] = set()
        for capability in build.get("capabilities") or []:
            entry = table.get(capability)
            if not entry:
                raise CiError(
                    f"{package.get('name', '?')}: no {libc}/{mode} package set "
                    f"for capability {capability!r}"
                )
            for raw in entry.get("packages") or []:
                out.add(
                    raw.replace("{arch}", target_arch).replace(
                        "{triple}", self._triple(libc, target_arch)
                    )
                )
        return out

    def _triple(self, libc: str, arch: str) -> str:
        try:
            return self.toolchains["triples"][libc][arch]
        except KeyError as exc:
            raise CiError(f"no {libc} triple for {arch}") from exc

    def required_host_packages(self, targets: list[Target]) -> set[str]:
        return self.inputs(targets)[0]

    def inputs(self, targets: list[Target]) -> tuple[set[str], set[str]]:
        """Return host packages and target-side ports built in the sandbox."""
        needed: set[str] = set()
        seen: set[str] = set()

        def add_tool(name: str) -> None:
            if name in needed:
                return
            needed.add(name)
            resolved = resolve_port(self.catalog, name)
            if resolved is None:
                return
            manifest = self.manifest(resolved)
            for dep in (manifest.get("package") or {}).get("depends") or []:
                if isinstance(dep, str):
                    add_tool(dep)

        def visit(name: str, default_arch: str) -> None:
            resolved = resolve_port(self.catalog, name)
            if resolved is None:
                # A build_dep_package with no port cannot be checked here; the
                # build will report it. A plain build_dep must be published.
                add_tool(name)
                return
            if resolved in seen:
                return
            seen.add(resolved)
            manifest = self.manifest(resolved)
            build = manifest.get("build") or {}
            for dep in build.get("build_deps") or []:
                if isinstance(dep, str):
                    add_tool(dep)
            for package in self.capability_packages(manifest, default_arch):
                add_tool(package)
            for dep in build.get("build_dep_packages") or []:
                if isinstance(dep, str):
                    visit(dep, default_arch)

        for target in targets:
            visit(target.package, target.arch)
        return needed, seen


def recovery_payload(port: Path) -> set[str]:
    """Read the signed FTR install lists embedded in this recovery recipe."""
    declared = load_toml(port / "package.toml").get("ci", {}).get("payload_packages")
    if declared is not None:
        if not isinstance(declared, list) or not all(isinstance(p, str) for p in declared):
            raise CiError(f"{port}: ci.payload_packages must be a list of package names")
        return set(declared)
    script = port / "build.sh"
    if not script.is_file():
        return set()
    # Recipes embed shell in Python strings, so continuations can be escaped
    # twice. Ignore the old prp-base command being replaced and local archives.
    text = re.sub(r"\\+\n", " ", script.read_text())
    prefix = '"$FTR" install --root "$STAGE" --arch "$ARCH" '
    packages = set()
    for line in text.splitlines():
        command = line.strip()
        if command.startswith(prefix) and not command.endswith("'''"):
            packages.update(shlex.split(command[len(prefix):], comments=True))
    return packages


def changed_paths(root: Path, before: str, ref: str) -> set[str] | None:
    """Diff the full push, including both sides of renames. None means full build."""
    for sha in (before, ref):
        if not 7 <= len(sha) <= 64 or any(c not in "0123456789abcdefABCDEF" for c in sha):
            raise CiError(f"invalid commit: {sha!r}")
    git = ["git", "-C", str(root)]
    if set(before) == {"0"} or subprocess.run(
        git + ["cat-file", "-e", before + "^{commit}"], capture_output=True
    ).returncode:
        print("[image-ci] push base unavailable; building all supported targets", file=sys.stderr)
        return None
    diff = subprocess.run(
        git + ["diff", "--name-only", "-z", "--no-renames", before, ref, "--"],
        capture_output=True,
    )
    if diff.returncode:
        raise CiError("git diff failed: " + os.fsdecode(diff.stderr))
    return {os.fsdecode(path) for path in diff.stdout.split(b"\0") if path}


def affected_images(
    resolver: ToolResolver, targets: list[Target], paths: set[str]
) -> tuple[list[Target], set[str], dict[str, set[str]]]:
    """Return selected images, changed host tools and published payloads by arch."""
    dirs = set()
    for path in paths:
        parts = Path(path).parts
        # Only site metadata directly under a device directory is excluded.
        if (len(parts) == 3 and parts[0] == "device"
                and (parts[2] == "status.toml" or parts[2].startswith("image."))
                and (resolver.ports_root / parts[0] / parts[1] / "device.toml").is_file()):
            continue
        dirs.add(Path(*parts[:2]))
    changed = {name for name, port in resolver.catalog.items()
               if port.relative_to(resolver.ports_root) in dirs}
    shared = "toolchains.toml" in paths or "tools/publish-images.py" in paths
    selected = []
    tools = set()
    payloads: dict[str, set[str]] = {}
    for target in targets:
        if target.kind in ("kernel", "device") and target.package not in changed:
            continue
        host, inputs = resolver.inputs([target])
        rebuild = changed & host
        payload = changed & recovery_payload(target.port) if target.kind == "prp" else set()
        helpers = {"default", "cross"}
        for name in inputs | (host & resolver.catalog.keys()):
            helpers.add(resolver.manifest(name).get("build", {}).get("type", "raw"))
        if not (shared or changed & inputs or rebuild or payload
                or f"device/{target.device}/device.toml" in paths
                or any(f"lib/build/{kind}.sh" in paths for kind in helpers)):
            continue
        selected.append(target)
        tools.update(rebuild)
        if payload:
            payloads.setdefault(target.arch, set()).update(payload)
    return selected, tools, payloads


def load_index(base_url: str, arch: str, timeout: float = 30.0) -> dict[str, str]:
    url = f"{base_url.rstrip('/')}/edge/{arch}/index.toml"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            data = tomllib.load(resp)
    except (OSError, urllib.error.URLError, tomllib.TOMLDecodeError) as exc:
        raise CiError(f"cannot read {url}: {exc}") from exc
    out: dict[str, str] = {}
    for entry in data.get("package") or []:
        name = entry.get("name")
        if isinstance(name, str):
            out[name] = str(entry.get("version", ""))
    return out


def _request_json(
    url: str,
    *,
    token: str | None = None,
    method: str = "GET",
    payload: dict | None = None,
    timeout: float = 30.0,
    attempts: int = 5,
) -> dict:
    data = None
    headers = {"Accept": "application/json"}
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = f"Bearer {token}"

    last_error: Exception | None = None
    for attempt in range(attempts):
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read()
            return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", "replace")
            if exc.code in (429, 500, 502, 503, 504) and attempt + 1 < attempts:
                last_error = CiError(f"{method} {url}: HTTP {exc.code}: {body[:300]}")
                time.sleep(min(2 ** attempt, 30))
                continue
            raise CiError(f"{method} {url}: HTTP {exc.code}: {body[:500]}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_error = exc
            if attempt + 1 < attempts:
                time.sleep(min(2 ** attempt, 30))
                continue
            raise CiError(f"{method} {url}: {exc}") from exc
        except json.JSONDecodeError as exc:
            raise CiError(f"{method} {url}: invalid JSON response") from exc
    raise CiError(f"{method} {url}: {last_error}")


def dispatch(
    base_url: str, token: str, arch: str, package: str, ref: str
) -> dict:
    url = (
        f"{base_url.rstrip('/')}/edge/{urllib.parse.quote(arch)}/"
        f"{urllib.parse.quote(package)}"
    )
    return _request_json(url, token=token, method="UPDATE", payload={"ref": ref})


def job_status(base_url: str, token: str, uuid: str, include_log: bool = False) -> dict:
    query = "?log=1" if include_log else ""
    url = f"{base_url.rstrip('/')}/_update/jobs/{uuid}{query}"
    return (_request_json(url, token=token).get("job") or {})


def dispatch_and_wait(
    *,
    base_url: str,
    token: str,
    arch: str,
    package: str,
    ref: str,
    timeout: float,
    poll_interval: float,
    dry_run: bool = False,
) -> dict:
    if dry_run:
        print(f"[image-ci] plan: dispatch {arch}/{package} ref={ref[:12]}")
        return {"status": "planned", "uuid": None}

    response = dispatch(base_url, token, arch, package, ref)
    job = response.get("job") or {}
    uuid = job.get("uuid")
    if not uuid:
        raise CiError(f"pkgd did not return a job uuid for {arch}/{package}: {response}")
    dedup = " (already active)" if response.get("deduplicated") else ""
    print(f"[image-ci] queued {arch}/{package} job {uuid}{dedup}")

    deadline = time.monotonic() + timeout
    last = None
    while True:
        job = job_status(base_url, token, uuid)
        status = job.get("status")
        if status != last:
            print(f"[image-ci] {arch}/{package}: {status}")
            last = status
        if status == "succeeded":
            return job
        if status == "failed":
            detail = job.get("error") or "no error recorded"
            log_tail = ""
            try:
                with_log = job_status(base_url, token, uuid, include_log=True)
                raw_log = with_log.get("log") or ""
                if isinstance(raw_log, list):
                    raw_log = "\n".join(str(line) for line in raw_log)
                log_tail = raw_log.strip()
            except CiError:
                pass
            message = f"{arch}/{package} failed: {detail}"
            if log_tail:
                message += "\n--- log tail ---\n" + log_tail[-4000:]
            raise CiError(message)
        if status not in ("queued", "running"):
            raise CiError(f"{arch}/{package}: unexpected job status {status!r}")
        if time.monotonic() >= deadline:
            raise CiError(
                f"{arch}/{package}: timed out after {int(timeout)}s (job {uuid})"
            )
        time.sleep(poll_interval)


def dependency_order(
    packages: set[str], resolver: ToolResolver, published: set[str]
) -> list[str]:
    """Topologically order tool packages, dependencies first."""
    order: list[str] = []
    visiting: set[str] = set()
    done: set[str] = set()

    def visit(package: str) -> None:
        if package in done or package in published:
            return
        if package in visiting:
            raise CiError(f"dependency cycle while ordering {package}")
        resolved = resolve_port(resolver.catalog, package)
        if resolved is None:
            raise CiError(
                f"cannot build {package}: no peacock-ports producer and it is "
                f"not published in {HOST_ARCH}"
            )
        visiting.add(package)
        manifest = resolver.manifest(resolved)
        package_table = manifest.get("package") or {}
        build = manifest.get("build") or {}
        for dep in package_table.get("depends") or []:
            if (
                isinstance(dep, str)
                and dep != package
                and dep in packages
                and dep not in published
            ):
                visit(dep)
        for dep in build.get("build_deps") or []:
            # Only order tools that are themselves in the build set. Published
            # deps are already satisfied, and unrelated ports must not drag
            # their whole build closure into this run. Self-references (gcc
            # rebuilding itself) are expected and not a cycle.
            if (
                isinstance(dep, str)
                and dep != package
                and dep in packages
                and dep not in published
            ):
                visit(dep)
        for dep in build.get("build_dep_packages") or []:
            if (
                isinstance(dep, str)
                and dep != package
                and dep in packages
                and dep not in published
            ):
                visit(dep)
        visiting.remove(package)
        done.add(package)
        order.append(package)

    for package in sorted(packages):
        visit(package)
    return order


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--base-url", default=DEFAULT_BASE_URL,
        help=f"pkgd base URL (default: {DEFAULT_BASE_URL})",
    )
    parser.add_argument(
        "--ref", default=os.environ.get("GITHUB_SHA", ""),
        help="commit SHA the worker must build (default: $GITHUB_SHA)",
    )
    parser.add_argument(
        "--since", help="only rebuild images affected since this commit SHA",
    )
    parser.add_argument(
        "--target", action="append", default=[],
        help="only build this package (repeatable)",
    )
    parser.add_argument(
        "--rebuild", action="append", default=[],
        help="force-rebuild a tool package before the images (repeatable)",
    )
    parser.add_argument(
        "--no-tools", action="store_true",
        help="skip the host-tool preflight (tools must already be published)",
    )
    parser.add_argument(
        "--list", action="store_true", help="print discovered targets and exit",
    )
    parser.add_argument(
        "--dry-run", action="store_true",
        help="print the plan without contacting pkgd",
    )
    parser.add_argument(
        "--timeout", type=float, default=DEFAULT_TIMEOUT,
        help=f"per-job timeout in seconds (default: {DEFAULT_TIMEOUT})",
    )
    parser.add_argument(
        "--poll-interval", type=float, default=DEFAULT_POLL,
        help=f"status poll interval in seconds (default: {DEFAULT_POLL})",
    )
    parser.add_argument(
        "--json", action="store_true", help="emit a machine-readable summary",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    resolver = ToolResolver(PORTS)
    targets, skipped = discover_targets(PORTS, include_ports=bool(args.since or args.target))

    if args.target:
        wanted = set(args.target)
        known = {t.package for t in targets}
        unknown = sorted(wanted - known)
        if unknown:
            raise CiError(
                "unknown or unsupported target(s): " + ", ".join(unknown)
            )
        targets = [t for t in targets if t.package in wanted]

    for reason in skipped:
        print(f"[image-ci] skip {reason}", file=sys.stderr)

    ref = args.ref.strip()
    if not ref:
        try:
            ref = subprocess.run(
                ["git", "-C", str(PORTS), "rev-parse", "HEAD"],
                check=True, capture_output=True, text=True,
            ).stdout.strip()
        except (OSError, subprocess.CalledProcessError) as exc:
            raise CiError("--ref is required (or set GITHUB_SHA)") from exc
    if len(ref) < 7 or any(c not in "0123456789abcdefABCDEF" for c in ref):
        raise CiError(f"invalid ref: {ref!r}")

    forced = set(args.rebuild)
    payloads = {}
    if args.since:
        paths = changed_paths(PORTS, args.since, ref)
        if paths is not None:
            targets, tools, payloads = affected_images(resolver, targets, paths)
            forced.update(tools)
            if not targets:
                print("[image-ci] no affected packages; skipping pkgd", file=sys.stderr)
                return 0

    if args.list:
        for target in targets:
            print(f"{target.package}\t{target.arch}\t{target.port}")
        return 0

    if not targets:
        raise CiError("no supported targets found")

    print("[image-ci] targets: " + ", ".join(t.label for t in targets))

    token = os.environ.get("PKGD_TOKEN", "")
    if not token and not args.dry_run:
        raise CiError("PKGD_TOKEN is not set; create an Authentik API token for a peacock-maintainers user and add it as a repository secret")

    index = {} if args.no_tools else load_index(args.base_url, HOST_ARCH)
    needed = resolver.required_host_packages(targets)
    missing = needed - set(index)
    build_set = set(missing) | forced
    if not args.no_tools and build_set:
        order = dependency_order(build_set, resolver, set(index) - forced)
        print(
            "[image-ci] tool build order: "
            + (" -> ".join(order) if order else "(nothing)")
        )
        for package in order:
            print(
                f"[image-ci] tool {package}: "
                + ("forced" if package in forced else "not published")
            )
            dispatch_and_wait(
                base_url=args.base_url,
                token=token,
                arch=HOST_ARCH,
                package=package,
                ref=ref,
                timeout=args.timeout,
                poll_interval=args.poll_interval,
                dry_run=args.dry_run,
            )

    for arch, packages in sorted(payloads.items()):
        for package in dependency_order(packages, resolver, set()):
            dispatch_and_wait(
                base_url=args.base_url, token=token, arch=arch, package=package,
                ref=ref, timeout=args.timeout, poll_interval=args.poll_interval,
                dry_run=args.dry_run,
            )

    failures: list[str] = []
    published: list[str] = []
    for target in targets:
        try:
            job = dispatch_and_wait(
                base_url=args.base_url,
                token=token,
                arch=target.arch,
                package=target.package,
                ref=ref,
                timeout=args.timeout,
                poll_interval=args.poll_interval,
                dry_run=args.dry_run,
            )
            published.append(target.package)
            print(f"[image-ci] OK {target.label} {job.get('uuid') or ''}".rstrip())
        except CiError as exc:
            failures.append(str(exc))
            print(f"[image-ci] FAIL {target.label}: {exc}", file=sys.stderr)

    if args.json:
        print(json.dumps({
            "ref": ref,
            "base_url": args.base_url,
            "published": published,
            "failed": failures,
        }, indent=2))

    if failures:
        print(f"[image-ci] {len(failures)} target(s) failed", file=sys.stderr)
        return 1
    print(f"[image-ci] done: {len(published)} target(s) published")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except CiError as exc:
        print(f"image-ci: error: {exc}", file=sys.stderr)
        raise SystemExit(1)
