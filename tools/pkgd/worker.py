#!/usr/bin/env python3
"""pkg-worker — host-side builder for pkgd jobs.

The worker runs on the genmirror host as the unprivileged ``tiel`` account.
It polls the SQLite queue written by pkgd, builds and signs one target at a
time in a bwrap sandbox over a normalized feather rootfs, and publishes the
result into the live Caddy tree.

Nothing here is reachable from the network: the worker only makes outbound
connections (git/HTTPS/peacock) and writes to local paths.
"""

from __future__ import annotations

import base64
import binascii
import fcntl
import gzip
import hashlib
import io
import json
import logging
import lzma
import os
import platform
import plistlib
import re
import shlex
import shutil
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib
import uuid
from email.utils import formatdate
from pathlib import Path

import jobqueue

LOG = logging.getLogger("pkg-worker")

ROOT = Path(os.environ.get("PKGD_ROOT", "/home/tiel/peacock/peacock-builder")).resolve()
PORTS = Path(os.environ.get("PEACOCK_PORTS_DIR", ROOT / "repo/peacock-ports")).resolve()
LIVE = Path(
    os.environ.get(
        "PKGD_LIVE", "/home/tiel/peacock/peacock-services/caddy/config/genmirror"
    )
).resolve()
BIN = Path(os.environ.get("PKGD_BIN", ROOT / "bin")).resolve()
HOME = Path(os.environ.get("PKGD_HOME", ROOT / "home")).resolve()
STATE = Path(os.environ.get("PKGD_STATE", ROOT / "state")).resolve()
OUT = Path(os.environ.get("PKGD_OUT", ROOT / "out")).resolve()
KEYS = Path(os.environ.get("PKGD_KEYS", ROOT / "keys")).resolve()
# Keep the literal /peacock/ segment: Peacock's work-dir safety check requires it.
FEATHER_ROOT = Path(
    os.environ.get("PKGD_FEATHER_ROOT", ROOT / "feather")
).resolve()
FEATHER_WORK = Path(
    os.environ.get("PKGD_FEATHER_WORK", FEATHER_ROOT / "peacock")
).resolve()

# Every feather build runs in the bwrap sandbox against a normalized PeacockOS
# feather rootfs; there is no distro chroot or package-manager fallback.
SANDBOX_ROOTFS_DIR = Path(
    os.environ.get("PKGD_SANDBOX_ROOTFS_DIR", ROOT / "peacock-var/rootfs")
).resolve()
SANDBOX_CONFIG = Path(
    os.environ.get("PKGD_SANDBOX_CONFIG", STATE / "peacock-sandbox.json")
).resolve()


def _host_arch() -> str:
    machine = platform.machine().lower()
    return {
        "amd64": "x86_64",
        "x86_64": "x86_64",
        "arm64": "aarch64",
        "aarch64": "aarch64",
        "armv7": "armv7",
        "armv7l": "armv7",
    }.get(machine, machine)


# Matches builder.HostArchString() on the worker host.
HOST_ARCH = _host_arch()
GENMIRROR_SEC = Path(
    os.environ.get("PKGD_GENMIRROR_SEC", KEYS / "genmirror/genmirror.sec")
).resolve()
# Native repos are built with `peacock build-native` in the flavor's own
# chroot. The worker is the only place that sees the distro signing keys.
NATIVE_BIN = Path(
    os.environ.get("PKGD_NATIVE_BIN", BIN / "peacock-native")
).resolve()
NATIVE_WORK = Path(
    os.environ.get("PKGD_NATIVE_WORK", ROOT / "native/peacock")
).resolve()
NATIVE_CONFIG = Path(
    os.environ.get("PKGD_NATIVE_CONFIG", STATE / "peacock-native.json")
).resolve()
NATIVE_KEYS = Path(
    os.environ.get("PKGD_NATIVE_KEYS", KEYS / "native")
).resolve()
NATIVE_GPG = Path(
    os.environ.get("PKGD_NATIVE_GPG", NATIVE_KEYS / "gpg")
).resolve()
NATIVE_ALPINE_KEY = Path(
    os.environ.get(
        "PKGD_NATIVE_ALPINE_KEY", NATIVE_KEYS / "alpine/peacock-native.rsa"
    )
).resolve()
NATIVE_VOID_KEY = Path(
    os.environ.get(
        "PKGD_NATIVE_VOID_KEY", NATIVE_KEYS / "void/peacock-native.rsa"
    )
).resolve()
NATIVE_GPG_KEY = NATIVE_GPG / "peacock-native.gpg"
NATIVE_GPG_ASC = NATIVE_GPG / "peacock-native.asc"
NATIVE_RPM_KEY = NATIVE_GPG / "RPM-GPG-KEY-peacock-native"
NATIVE_ALPINE_PUB = NATIVE_ALPINE_KEY.with_name(NATIVE_ALPINE_KEY.name + ".pub")
NATIVE_VOID_PLIST = NATIVE_KEYS / "void/peacock-native.plist"
NATIVE_GPG_FPR = os.environ.get("PKGD_NATIVE_GPG_FPR", "").strip()
NATIVE_VOID_SIGNER = "PeacockOS Native <native@peacockos.org>"
NATIVE_OUT = Path(
    os.environ.get("PKGD_NATIVE_OUT", OUT / "native")
).resolve()
NATIVE_BUILD = Path(
    os.environ.get("PKGD_NATIVE_BUILD", OUT / "native-build")
).resolve()
NATIVE_JOBS = int(os.environ.get("PKGD_NATIVE_JOBS", "4"))

# Repo arch spelling per flavor. Debian and Kali publish arm64.
NATIVE_REPO_ARCH = {
    "arch": "aarch64",
    "alpine": "aarch64",
    "debian": "arm64",
    "kali": "arm64",
    "fedora": "aarch64",
    "opensuse": "aarch64",
    "void": "aarch64",
}
NATIVE_BUILD_ARCH = {"aarch64": "aarch64", "arm64": "aarch64"}
NATIVE_KEY_NAMES = {
    "arch": "peacock-native.gpg",
    "alpine": "peacock-native.rsa.pub",
    "debian": "peacock-native.asc",
    "kali": "peacock-native.asc",
    "fedora": "RPM-GPG-KEY-peacock-native",
    "opensuse": "RPM-GPG-KEY-peacock-native",
    "void": "peacock-native.plist",
}
NATIVE_ARTIFACT_SUFFIXES = {
    "arch": ".pkg.tar.zst",
    "alpine": ".apk",
    "debian": ".deb",
    "kali": ".deb",
    "fedora": ".rpm",
    "opensuse": ".rpm",
    "void": ".xbps",
}
LOG_DIR = STATE / "logs"
LOCK_PATH = STATE / "worker.lock"
BUILD_TIMEOUT = int(os.environ.get("PKGD_BUILD_TIMEOUT", "7200"))
POLL_SECONDS = float(os.environ.get("PKGD_POLL_SECONDS", "2"))
# Both PeacockOS feather rootfs generations are provisioned on the worker.
# aarch64 is the primary target; x86_64 is also a first-class target (and the
# host rootfs for cross/binary builds).
SUPPORTED_ARCHES = {"aarch64", "x86_64"}
# Cross builds use the host-arch rootfs; qemu builds use the target.
SANDBOX_ROOTFS_ARCHES = sorted(SUPPORTED_ARCHES | {HOST_ARCH})

STOP = False


class BuildError(Exception):
    pass


def _stop(*_args):
    global STOP
    STOP = True


def log_line(log, message: str) -> None:
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    log.write(f"[{stamp}] {message}\n")
    log.flush()


def base_env(ports_root: Path | None = None) -> dict[str, str]:
    env = {
        "PATH": f"{BIN}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "HOME": str(HOME),
        "LANG": "C.UTF-8",
        "LC_ALL": "C.UTF-8",
        "PEACOCK_PORTS_DIR": str(ports_root or PORTS),
        "PKGD_ROOT": str(ROOT),
        "PKGD_BIN": str(BIN),
        "PKGD_FEATHER_ROOT": str(FEATHER_ROOT),
        "PKGD_FEATHER_WORK": str(FEATHER_WORK),
        "TMPDIR": str(ROOT / "tmp"),
        "GIT_TERMINAL_PROMPT": "0",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    for key in (
        "http_proxy", "https_proxy", "no_proxy",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY",
        "SSL_CERT_FILE", "SSL_CERT_DIR",
    ):
        if key in os.environ:
            env[key] = os.environ[key]
    return env


def run_cmd(
    args: list[str | Path],
    log,
    *,
    env: dict[str, str] | None = None,
    timeout: int | None = None,
    cwd: Path | None = None,
) -> None:
    argv = [str(a) for a in args]
    log_line(log, "$ " + shlex.join(argv))
    try:
        proc = subprocess.Popen(
            argv,
            cwd=str(cwd or ROOT),
            env=env or base_env(),
            stdout=log,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
            bufsize=1,
        )
    except FileNotFoundError as exc:
        raise BuildError(f"command not found: {argv[0]}") from exc

    try:
        rc = proc.wait(timeout=timeout or BUILD_TIMEOUT)
    except subprocess.TimeoutExpired:
        log_line(log, f"timeout after {timeout or BUILD_TIMEOUT}s; terminating {argv[0]}")
        try:
            os.killpg(proc.pid, signal.SIGTERM)
            rc = proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            rc = proc.wait()
        raise BuildError(f"timed out: {argv[0]}")
    if rc != 0:
        raise BuildError(f"command failed with status {rc}: {shlex.join(argv)}")


def run_cmd_output(
    args: list[str | Path],
    log,
    *,
    env: dict[str, str] | None = None,
    timeout: int | None = None,
    cwd: Path | None = None,
) -> str:
    """Run a command, returning stripped stdout. Used for git plumbing."""
    argv = [str(a) for a in args]
    log_line(log, "$ " + shlex.join(argv))
    try:
        proc = subprocess.run(
            argv,
            cwd=str(cwd or ROOT),
            env=env or base_env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout or BUILD_TIMEOUT,
        )
    except FileNotFoundError as exc:
        raise BuildError(f"command not found: {argv[0]}") from exc
    except subprocess.TimeoutExpired as exc:
        raise BuildError(f"timed out: {argv[0]}") from exc
    output = proc.stdout.strip()
    if output:
        log_line(log, output)
    if proc.returncode != 0:
        raise BuildError(
            f"command failed with status {proc.returncode}: {shlex.join(argv)}"
        )
    return output


def load_toml(path: Path) -> dict:
    try:
        with open(path, "rb") as fh:
            return tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise BuildError(f"cannot read {path}: {exc}") from exc


def build_dep_packages(port_manifest: dict) -> list[str]:
    """Return a port's local build_dep_packages, tolerating string/list."""
    build = port_manifest.get("build") or {}
    deps = build.get("build_dep_packages") or []
    if isinstance(deps, str):
        deps = [deps]
    if not isinstance(deps, list):
        raise BuildError("build.build_dep_packages must be a list of package names")
    return [str(dep) for dep in deps]


def sandbox_chroot_arch(port_manifest: dict, target_arch: str) -> str:
    """Pick the rootfs arch the same way peacock resolves qemu.

    The worker never passes --use-qemu/--cross-compile, so the manifest's
    use_qemu wins; otherwise a cross_compile prefix means a host cross build,
    and a foreign target defaults to qemu in the target chroot.
    """
    build = port_manifest.get("build") or {}
    use_qemu = build.get("use_qemu")
    if use_qemu is None:
        if build.get("cross_compile"):
            use_qemu = False
        else:
            use_qemu = target_arch != HOST_ARCH
    return target_arch if use_qemu else HOST_ARCH


def sandbox_rootfs_for(port_manifest: dict, target_arch: str) -> Path:
    """Return the feather rootfs used for this build.

    The bwrap path runs the PeacockOS-native builder against a feather rootfs
    for every supported arch.  ``build_dep_packages`` is resolved recursively
    with the same toolchain and merged into the consumer build; Peacock picks
    a sibling rootfs when a dependency executes in a different chroot arch.
    """
    return SANDBOX_ROOTFS_DIR / sandbox_chroot_arch(port_manifest, target_arch)


def write_sandbox_config() -> None:
    """Write the Peacock config used by sandbox builds.

    The sandbox gets its own work dir (the feather work tree) so its build
    dirs, cache, and packages/<arch> artifacts land where the worker already
    looks for them.
    """
    SANDBOX_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    SANDBOX_CONFIG.write_text(
        json.dumps({"work_dir": str(FEATHER_WORK)}, indent=2) + "\n",
        encoding="utf-8",
    )
    os.chmod(SANDBOX_CONFIG, 0o644)


def feather_build_argv(
    name: str, arch: str, flavor: str, sandbox_rootfs: Path
) -> list[str]:
    # Both arches run the PeacockOS-native builder against their feather
    # rootfs: missing build deps come from the rootfs's own signed feather
    # repo (build_dep_sysroot) and are signed with the normal repo key.
    return [
        str(BIN / "peacock-feather"),
        "--config", str(SANDBOX_CONFIG),
        "build-packages",
        "--arch", arch,
        "--flavor", flavor,
        "-p", name,
        "--rebuild",
        "--sandbox",
        "--sandbox-rootfs", str(sandbox_rootfs),
    ]


def seed_tree(live_dir: Path, out_dir: Path, suffixes: tuple[str, ...], log) -> None:
    """Populate the staging tree from the live repo on first use.

    Without this a single-package rebuild would regenerate an index containing
    only the rebuilt package.  ``rsync`` excludes the timestamped .bak copies
    left by earlier manual publishes.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    have_payload = any(
        p.is_file() and p.name.endswith(suffixes)
        for p in out_dir.iterdir()
    )
    if have_payload:
        return
    if live_dir.is_dir():
        log_line(log, f"seeding {out_dir} from {live_dir}")
        run_cmd(
            ["rsync", "-a", "--exclude", "*.bak*", str(live_dir) + "/", str(out_dir) + "/"],
            log,
            timeout=1800,
        )
    else:
        log_line(log, f"no live tree at {live_dir}; starting empty")


def read_feather_manifest(path: Path) -> dict:
    try:
        with tarfile.open(path, "r:gz") as tf:
            member = next(
                (n for n in tf.getnames() if n == "manifest.toml" or n.endswith("/manifest.toml")),
                None,
            )
            if member is None:
                raise BuildError(f"{path} has no manifest.toml")
            handle = tf.extractfile(member)
            if handle is None:
                raise BuildError(f"{path}: cannot read manifest.toml")
            return tomllib.loads(handle.read().decode("utf-8", "replace"))
    except (tarfile.TarError, tomllib.TOMLDecodeError) as exc:
        raise BuildError(f"cannot read {path}: {exc}") from exc


def find_port_dir(name: str, ports_root: Path | None = None) -> Path | None:
    root = ports_root or PORTS
    for child in sorted(root.iterdir()):
        if not child.is_dir() or child.name.startswith("."):
            continue
        candidate = child / name / "package.toml"
        if candidate.is_file():
            return candidate.parent
    # Device ports live at device/<codename> but declare the package name
    # device-<codename>, and Peacock resolves ports by directory name. Match
    # the declared package name as a fallback so published device packages
    # can be found again.
    for child in sorted(root.iterdir()):
        if not child.is_dir() or child.name.startswith("."):
            continue
        for port in sorted(child.iterdir()):
            if not port.is_dir() or port.name.startswith("."):
                continue
            manifest_path = port / "package.toml"
            if not manifest_path.is_file():
                continue
            try:
                manifest = load_toml(manifest_path)
            except BuildError:
                continue
            declared = (manifest.get("package") or {}).get("name")
            if declared == name:
                return port
    return None


def find_port_dir_for_target(
    target: str, ports_root: Path | None = None
) -> Path | None:
    """Resolve a build target to its port, including unpublished packages.

    An archive target normally exists in the live repo, so its manifest names
    the port. For a first build there is no archive yet: match the longest
    port name that prefixes the archive stem. A bare package name is used
    directly.
    """
    if not target:
        return None
    if not target.endswith(".feather"):
        return find_port_dir(target, ports_root)

    stem = target[: -len(".feather")]
    root = ports_root or PORTS
    matches: list[tuple[int, Path]] = []
    for category in sorted(root.iterdir()):
        if not category.is_dir() or category.name.startswith("."):
            continue
        for child in sorted(category.iterdir()):
            if not child.is_dir() or child.name.startswith("."):
                continue
            manifest_path = child / "package.toml"
            if not manifest_path.is_file():
                continue
            manifest = load_toml(manifest_path)
            name = (manifest.get("package") or {}).get("name")
            if not isinstance(name, str) or not name:
                continue
            if stem.startswith(name + "-"):
                matches.append((len(name), child))
    if not matches:
        return None
    matches.sort(key=lambda item: item[0], reverse=True)
    return matches[0][1]


def choose_flavors(manifest: dict) -> list[str]:
    pkg = manifest.get("package") or {}
    flavors = pkg.get("flavor") or []
    if isinstance(flavors, str):
        flavors = [flavors]
    unsupported = sorted({str(f) for f in flavors} - {"arch"})
    if unsupported:
        raise BuildError(
            "unsupported non-feather flavor(s): " + ", ".join(unsupported)
        )
    return ["arch"]


def feather_artifacts(arch: str, name: str, since: float) -> list[Path]:
    """Return every artifact this package build produced, main + subpackages.

    A port can stage more than one package (for example a kernel port that
    emits both ``linux-dev`` and ``linux-dev-prp``). The main package and its
    subpackages all need their own signed entry in the live repo, so select
    them by manifest name instead of guessing from mtime.
    """
    pkg_dir = FEATHER_WORK / "packages" / arch
    if not pkg_dir.is_dir():
        return []
    candidates = [
        p for p in pkg_dir.glob(name + "-*.feather")
        if p.is_file() and p.stat().st_mtime >= since - 5
    ]
    artifacts: list[Path] = []
    for path in candidates:
        try:
            manifest = read_feather_manifest(path)
        except BuildError:
            continue
        other = (manifest.get("package") or {}).get("name")
        if other == name or (
            isinstance(other, str) and other.startswith(name + "-")
        ):
            artifacts.append(path)
    return sorted(artifacts, key=lambda p: (p.stat().st_mtime, p.name))


def prune_old_feathers(out_dir: Path, name: str, keep: str, log) -> None:
    for path in sorted(out_dir.glob("*.feather")):
        if path.name == keep:
            continue
        try:
            manifest = read_feather_manifest(path)
            other = (manifest.get("package") or {}).get("name")
        except BuildError:
            continue
        if other != name:
            continue
        sig = Path(str(path) + ".sig")
        path.unlink()
        if sig.exists():
            sig.unlink()
        log_line(log, f"pruned old artifact {path.name}")


def cleanup_feather_build_dirs(stems: list[str], log) -> None:
    """Remove the build trees of artifacts that were just published.

    peacock-feather wipes a build dir when it rebuilds the same
    package-version-arch, but nothing removes it after a successful package.
    Left alone the trees accumulate one per built version (39G by
    2026-12-07). The worker therefore deletes the tree of every artifact it
    published in this job. A build that fails never reaches this call, so its
    tree stays on disk for inspection until the next retry of that version.
    """
    build_root = FEATHER_WORK / "build"
    if not build_root.is_dir():
        return
    for stem in sorted(set(stems)):
        path = build_root / stem
        if not path.is_dir():
            continue
        try:
            shutil.rmtree(path)
        except OSError as exc:
            log_line(log, f"warning: could not remove build dir {path.name}: {exc}")
        else:
            log_line(log, f"removed build dir {path.name}")


def verify_feather_index(out_dir: Path, rebuilt: list[str] | None, log) -> None:
    index_path = out_dir / "index.toml"
    sig_path = out_dir / "index.toml.sig"
    if not index_path.is_file() or not sig_path.is_file():
        raise BuildError("feather index or signature was not written")
    if sig_path.stat().st_size == 0:
        raise BuildError("feather index signature is empty")
    try:
        index = load_toml(index_path)
    except BuildError:
        raise
    packages = index.get("package") or []
    if not isinstance(packages, list) or not packages:
        raise BuildError("feather index contains no packages")
    if rebuilt:
        archives = {
            p.get("archive") for p in packages if isinstance(p, dict)
        }
        missing = [archive for archive in rebuilt if archive not in archives]
        if missing:
            raise BuildError(
                "feather index does not list rebuilt archive(s): "
                + ", ".join(missing)
            )
    log_line(log, f"verified feather index with {len(packages)} package(s)")


def publish_feather(out_dir: Path, live_dir: Path, log) -> None:
    live_dir.mkdir(parents=True, exist_ok=True)
    run_cmd(
        [
            "rsync", "-a", "--delay-updates", "--chmod=D755,F644",
            "--exclude", "*.bak*",
            "--exclude", "index.toml", "--exclude", "index.toml.sig",
            str(out_dir) + "/", str(live_dir) + "/",
        ],
        log,
        timeout=3600,
    )
    run_cmd(
        [
            "rsync", "-a", "--delay-updates", "--chmod=D755,F644",
            "--include", "index.toml", "--include", "index.toml.sig",
            "--exclude", "*",
            str(out_dir) + "/", str(live_dir) + "/",
        ],
        log,
        timeout=600,
    )
    # The published index must be byte-identical to the signed staging copy.
    staged = (out_dir / "index.toml").read_bytes()
    published = (live_dir / "index.toml").read_bytes()
    if hashlib.sha256(staged).digest() != hashlib.sha256(published).digest():
        raise BuildError("published feather index does not match the staged index")
    log_line(log, f"published feather repo to {live_dir}")


def prepare_ports_tree(job: dict, log) -> tuple[Path, Path | None]:
    """Materialise the requested commit as a detached ports worktree.

    CI sends the exact commit it pushed; building the worker's mutable
    checkout instead would race with concurrent pushes. The shared checkout
    only fetches, so it is never left on an unexpected branch.
    """
    ref = (job.get("ref") or "").strip()
    if not ref:
        return PORTS, None
    worktree = STATE / "worktrees" / f"job-{job['id']}-{ref[:12]}"
    worktree.parent.mkdir(parents=True, exist_ok=True)
    remove_ports_worktree(worktree, log)
    run_cmd(
        ["git", "-C", PORTS, "fetch", "--no-tags", "--quiet", "origin", ref],
        log,
        timeout=1800,
    )
    commit = run_cmd_output(
        ["git", "-C", PORTS, "rev-parse", "FETCH_HEAD"],
        log,
        timeout=60,
    )
    if not commit:
        raise BuildError(f"could not resolve ref {ref}")
    run_cmd(
        ["git", "-C", PORTS, "worktree", "add", "--detach", "--force",
         worktree, commit],
        log,
        timeout=300,
    )
    log_line(log, f"ports worktree {worktree} at {commit}")
    return worktree, worktree


def remove_ports_worktree(worktree: Path | None, log) -> None:
    if worktree is None or not worktree.exists():
        return
    try:
        run_cmd(
            ["git", "-C", PORTS, "worktree", "remove", "--force", worktree],
            log,
            timeout=300,
        )
    except BuildError as exc:
        log_line(log, f"warning: could not remove ports worktree: {exc}")
    try:
        run_cmd(
            ["git", "-C", PORTS, "worktree", "prune"],
            log,
            timeout=60,
        )
    except BuildError:
        pass


def publish_images(ports_root: Path, log) -> None:
    """Refresh the live image tree after an image package is published."""
    script = ports_root / "tools/publish-images.py"
    if not script.is_file():
        raise BuildError(f"image publisher not found: {script}")
    run_cmd(
        [
            sys.executable,
            script,
            "--live",
            str(LIVE),
            "--sign-bin",
            str(BIN / "ftr-sign"),
            "--sign-key",
            str(GENMIRROR_SEC),
        ],
        log,
        env=base_env(ports_root),
        timeout=3600,
    )


def build_feather(job: dict, log, ports_root: Path | None = None) -> dict:
    ports_root = ports_root or PORTS
    channel = job["channel"]
    arch = job["arch"]
    target = job["target"]
    if arch not in SUPPORTED_ARCHES:
        raise BuildError(f"no feather build arch provisioned for {arch!r}")

    out_dir = OUT / "feather" / channel / arch
    live_dir = LIVE / channel / arch
    seed_tree(live_dir, out_dir, (".feather",), log)

    rebuilt: list[str] | None = None
    build_stems: list[str] = []
    name: str | None = None
    if target:
        source = out_dir / target
        if not source.is_file():
            source = live_dir / target
        port_dir: Path | None
        if source.is_file():
            manifest = read_feather_manifest(source)
            name = (manifest.get("package") or {}).get("name")
            if not isinstance(name, str) or not name:
                raise BuildError(f"{target}: manifest has no package.name")
            port_dir = find_port_dir(name, ports_root)
            if port_dir is None:
                raise BuildError(
                    f"no peacock-ports producer for feather package {name!r}"
                )
        else:
            # First publication: no archive exists yet, so resolve the port
            # from the target itself and build its current version.
            port_dir = find_port_dir_for_target(target, ports_root)
            if port_dir is None:
                raise BuildError(
                    f"feather package not found and no port matches: {target}"
                )
            manifest = load_toml(port_dir / "package.toml")
            name = (manifest.get("package") or {}).get("name")
            if not isinstance(name, str) or not name:
                raise BuildError(f"{port_dir}/package.toml has no package.name")
            log_line(log, f"target {target} is not published yet; bootstrapping {name}")
        port_manifest = load_toml(port_dir / "package.toml")
        if (port_manifest.get("package") or {}).get("name") != name:
            raise BuildError(f"{port_dir}/package.toml does not declare {name!r}")
        dep_packages = build_dep_packages(port_manifest)

        since = time.time()
        artifacts: list[Path] = []
        for flavor in choose_flavors(manifest):
            sandbox_rootfs = sandbox_rootfs_for(port_manifest, arch)
            log_line(
                log,
                f"=== building feather {name} (flavor {flavor}, sandbox)",
            )
            log_line(log, f"sandbox rootfs: {sandbox_rootfs}")
            if dep_packages:
                log_line(
                    log,
                    "sandbox build_dep_packages: " + ", ".join(dep_packages),
                )
            run_cmd(
                feather_build_argv(port_dir.name, arch, flavor, sandbox_rootfs),
                log,
                env=base_env(ports_root),
                timeout=BUILD_TIMEOUT,
            )
            artifacts = feather_artifacts(arch, name, since)
            if artifacts:
                break
            log_line(log, f"peacock skipped {name} for flavor {flavor}")
        if not artifacts:
            raise BuildError(f"peacock produced no .feather for {name}")

        # Artifact stems match peacock-feather's build dir names
        # (<name>-<version>-<arch>); remember them for post-publish cleanup.
        build_stems = [artifact.stem for artifact in artifacts]

        rebuilt = []
        for artifact in artifacts:
            dest = out_dir / artifact.name
            shutil.copy2(artifact, dest)
            os.chmod(dest, 0o644)
            sig = Path(str(dest) + ".sig")
            run_cmd(
                [BIN / "ftr-sign", GENMIRROR_SEC, dest, sig],
                log,
                timeout=600,
            )
            os.chmod(sig, 0o644)
            artifact_manifest = read_feather_manifest(artifact)
            artifact_name = (artifact_manifest.get("package") or {}).get("name")
            prune_old_feathers(
                out_dir, artifact_name or name, dest.name, log
            )
            rebuilt.append(dest.name)
            log_line(log, f"published artifact {dest.name}")

    index_path = out_dir / "index.toml"
    run_cmd(
        [
            BIN / "ftr", "index",
            "--arch", arch,
            "--name", "peacock",
            "-o", index_path,
            out_dir,
        ],
        log,
        timeout=1800,
    )
    run_cmd(
        [BIN / "ftr-sign", GENMIRROR_SEC, index_path, Path(str(index_path) + ".sig")],
        log,
        timeout=600,
    )
    verify_feather_index(out_dir, rebuilt, log)
    publish_feather(out_dir, live_dir, log)

    # Image packages are only half-published in the feather repo: refresh the
    # signed per-device image tree from the just-updated index.
    images = False
    if name and name.startswith(("prp-", "minkernel-")):
        log_line(log, f"publishing image tree for {name}")
        publish_images(ports_root, log)
        images = True

    # The build tree has served its purpose once the artifact is published.
    # Failed builds return early above and keep theirs for debugging.
    cleanup_feather_build_dirs(build_stems, log)

    return {
        "kind": "feather",
        "channel": channel,
        "arch": arch,
        "package": name,
        "artifact": rebuilt[-1] if rebuilt else None,
        "artifacts": rebuilt or [],
        "index": str(index_path),
        "live_dir": str(live_dir),
        "images": images,
    }


# ---------------------------------------------------------------------------
# Native packages
#
# Native jobs build a flavor's packages with `peacock build-native` inside the
# flavor's own rootfs, sign them with that distro's key, regenerate the repo
# metadata, and publish the result under native/<flavor>/<channel>/<arch>/.
# The worker is the only process that sees the native signing keys.
# ---------------------------------------------------------------------------

NATIVE_SKIP_DIRS = {
    "blueprints", "docs", "flavors", "lib", "out", "tests", "tools",
    "__pycache__",
}


def native_repo_arch(flavor: str) -> str:
    try:
        return NATIVE_REPO_ARCH[flavor]
    except KeyError as exc:
        raise BuildError(f"unsupported native flavor: {flavor!r}") from exc


def native_build_arch(repo_arch: str) -> str:
    try:
        return NATIVE_BUILD_ARCH[repo_arch]
    except KeyError as exc:
        raise BuildError(f"unsupported native repo arch: {repo_arch!r}") from exc


def native_stage_dir(flavor: str, channel: str, repo_arch: str) -> Path:
    # Alpine's repository root contains both <arch>/ and noarch/; every other
    # flavor keeps the arch directory as the repository root.
    if flavor == "alpine":
        return NATIVE_OUT / flavor / channel
    return NATIVE_OUT / flavor / channel / repo_arch


def native_live_dir(flavor: str, channel: str, repo_arch: str) -> Path:
    if flavor == "alpine":
        return LIVE / "native" / flavor / channel
    return LIVE / "native" / flavor / channel / repo_arch


def native_rootfs(flavor: str, build_arch: str) -> Path:
    return NATIVE_WORK / "native-root" / flavor / build_arch


def void_key_fingerprint(pem: bytes) -> str:
    """Return xbps's OpenSSH-style MD5 fingerprint for an RSA public key PEM.

    xbps stores repository keys as /var/db/xbps/keys/<fingerprint>.plist and
    looks them up by the MD5 of the SSH wire encoding of (e, n) — see
    lib/pubkey2fp.c. Computing it locally lets the worker install the key
    non-interactively instead of answering xbps's import prompt.
    """

    def read_der(data: bytes, pos: int) -> tuple[int, bytes, int]:
        tag = data[pos]
        length = data[pos + 1]
        pos += 2
        if length & 0x80:
            nbytes = length & 0x7F
            length = int.from_bytes(data[pos:pos + nbytes], "big")
            pos += nbytes
        return tag, data[pos:pos + length], pos + length

    lines = [line for line in pem.splitlines() if not line.startswith(b"-----")]
    try:
        der = base64.b64decode(b"".join(lines), validate=True)
        tag, spki, _ = read_der(der, 0)
        if tag != 0x30:
            raise ValueError("not a sequence")
        tag, _, pos = read_der(spki, 0)
        if tag != 0x30:
            raise ValueError("missing algorithm identifier")
        tag, bits, _ = read_der(spki, pos)
        if tag != 0x03 or not bits or bits[0] != 0:
            raise ValueError("missing public key bit string")
        tag, rsakey, _ = read_der(bits, 1)
        if tag != 0x30:
            raise ValueError("not an RSAPublicKey")
        tag, modulus, pos = read_der(rsakey, 0)
        if tag != 0x02:
            raise ValueError("missing modulus")
        tag, exponent, _ = read_der(rsakey, pos)
        if tag != 0x02:
            raise ValueError("missing exponent")
    except (IndexError, binascii.Error, ValueError) as exc:
        raise BuildError(f"invalid native RSA public key: {exc}") from exc

    def ssh_string(value: bytes) -> bytes:
        if value and value[0] & 0x80:
            value = b"\x00" + value
        return struct.pack(">I", len(value)) + value

    blob = struct.pack(">I", 7) + b"ssh-rsa"
    blob += ssh_string(exponent) + ssh_string(modulus)
    digest = hashlib.md5(blob).digest()
    return ":".join(f"{byte:02x}" for byte in digest)


def native_provision_void_repo(root: Path, live: Path, key_name: str, log) -> bool:
    """Expose the published Void native packages to the build root.

    xbps verifies directory repositories like any other signed remote, so the
    copy includes the key plist and the worker imports it into the root's key
    directory using the fingerprint xbps computes. This lets a port list an
    earlier Peacock package (gmobile, feedbackd, phosh, ...) in
    [native].makedepends even though that package is not in the upstream Void
    repos.

    The root may not exist yet on the very first native job; the caller
    retries once after the build bootstraps it.
    """
    if not root.is_dir():
        return False
    if not live.is_dir():
        log_line(log, f"no live native repo at {live}; skipping local repo setup")
        return False
    if not any(live.glob("*-repodata")):
        log_line(log, f"native repo at {live} has no index yet; skipping local repo setup")
        return False
    dest = root / "native-local"
    run_cmd(["sudo", "mkdir", "-p", str(dest)], log)
    run_cmd(
        [
            "sudo", "rsync", "-a", "--delete",
            "--exclude", "*.bak*",
            str(live) + "/", str(dest) + "/",
        ],
        log,
        timeout=1800,
    )
    key_src = dest / key_name
    if not key_src.is_file():
        raise BuildError(f"native repo key {key_name} is missing from {live}")
    try:
        pem = plistlib.loads(key_src.read_bytes())["public-key"]
        if not isinstance(pem, (bytes, bytearray)):
            raise ValueError("public-key is not binary data")
        fingerprint = void_key_fingerprint(bytes(pem))
    except Exception as exc:
        raise BuildError(f"cannot read native repo key {key_src}: {exc}") from exc
    key_dir = root / "var" / "db" / "xbps" / "keys"
    run_cmd(["sudo", "mkdir", "-p", str(key_dir)], log)
    run_cmd(
        ["sudo", "install", "-m", "644", str(key_src),
         str(key_dir / f"{fingerprint}.plist")],
        log,
    )
    log_line(log, f"imported Void native repo key {fingerprint}")
    conf_dir = root / "etc" / "xbps.d"
    run_cmd(["sudo", "mkdir", "-p", str(conf_dir)], log)
    conf = conf_dir / "20-peacock-native-local.conf"
    fd, tmp = tempfile.mkstemp(prefix="pkgd-xbps-", suffix=".conf")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write("repository=/native-local\n")
        run_cmd(["sudo", "install", "-m", "644", tmp, str(conf)], log)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    # Same version + changed bytes (a rebuilt package) would fail xbps's
    # cached-archive checksum; drop only the native artifacts from the cache.
    cache = root / "var" / "cache" / "xbps"
    if cache.is_dir():
        for package in dest.glob("*.xbps"):
            cached = cache / package.name
            if cached.exists():
                run_cmd(["sudo", "rm", "-f", str(cached)], log)
    log_line(log, f"configured Void build repo /native-local from {live}")
    return True


def write_native_config() -> None:
    """Write the Peacock config used by `peacock build-native`."""
    NATIVE_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    NATIVE_WORK.mkdir(parents=True, exist_ok=True)
    NATIVE_CONFIG.write_text(
        json.dumps({"work_dir": str(NATIVE_WORK)}, indent=2) + "\n",
        encoding="utf-8",
    )
    os.chmod(NATIVE_CONFIG, 0o644)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def native_gpg_fpr() -> str:
    if NATIVE_GPG_FPR:
        return NATIVE_GPG_FPR
    try:
        value = (NATIVE_GPG / "fingerprint.txt").read_text(encoding="utf-8").strip()
    except OSError as exc:
        raise BuildError(f"cannot read native GPG fingerprint: {exc}") from exc
    if not value:
        raise BuildError("native GPG fingerprint is empty")
    return value


def native_port_packages(ports_root: Path, flavor: str) -> dict[str, dict]:
    """Return every port that opts into native packaging for this flavor.

    A port participates when its package.toml has a ``[native]`` table and its
    [package].flavor list either omits the flavor axis or names this flavor.
    """
    packages: dict[str, dict] = {}
    for category in sorted(ports_root.iterdir()):
        if (
            not category.is_dir()
            or category.name.startswith(".")
            or category.name in NATIVE_SKIP_DIRS
        ):
            continue
        for port in sorted(category.iterdir()):
            if not port.is_dir() or port.name.startswith("."):
                continue
            manifest_path = port / "package.toml"
            if not manifest_path.is_file():
                continue
            try:
                manifest = load_toml(manifest_path)
            except BuildError:
                continue
            native = manifest.get("native")
            if not isinstance(native, dict):
                continue
            pkg = manifest.get("package") or {}
            name = pkg.get("name")
            if not isinstance(name, str) or not name:
                continue
            flavors = pkg.get("flavor") or []
            if isinstance(flavors, str):
                flavors = [flavors]
            if flavors and flavor not in {str(f) for f in flavors}:
                continue
            arch = native.get("arch") or []
            if isinstance(arch, str):
                arch = [arch]
            noarch = any(
                str(a).strip().lower() in ("any", "noarch", "all")
                for a in arch
            )
            packages[name] = {
                "port": port,
                "manifest": manifest,
                "noarch": noarch,
            }
    return packages


def native_artifact_owner(
    filename: str, packages: dict[str, dict], suffix: str
) -> str | None:
    """Return the package name that owns an artifact filename.

    Package names are prefixes of their artifact names, so choose the longest
    matching name. Companions (``.sig`` / ``.sig2``) resolve to the package.
    """
    stem = filename
    for extra in (".sig2", ".sig"):
        if stem.endswith(extra):
            stem = stem[: -len(extra)]
            break
    if not stem.endswith(suffix):
        return None
    stem = stem[: -len(suffix)]
    owner: str | None = None
    for name in packages:
        if (
            stem == name
            or stem.startswith(name + "-")
            or stem.startswith(name + "_")
        ):
            if owner is None or len(name) > len(owner):
                owner = name
    return owner


def native_resolve_target(
    target: str, packages: dict[str, dict], suffix: str
) -> str | None:
    if not target:
        return None
    if target in packages:
        return target
    owner = native_artifact_owner(target, packages, suffix)
    if owner is not None:
        return owner
    raise BuildError(
        f"no [native] port matches target {target!r} for this flavor"
    )


def native_build_argv(
    ports_root: Path, flavor: str, out_dir: Path, names: list[str]
) -> list[str]:
    argv = [
        str(NATIVE_BIN),
        "--config", str(NATIVE_CONFIG),
        "build-native",
        "--flavor", flavor,
        "--arch", native_build_arch(native_repo_arch(flavor)),
        "--ports-root", str(ports_root),
        "--out", str(out_dir),
        "--jobs", str(NATIVE_JOBS),
    ]
    if flavor == "alpine":
        # abuild embeds this key's name in every package signature; the
        # matching .pub is installed by the device from the repo.
        argv += ["--sign-key", str(NATIVE_ALPINE_KEY)]
    argv += names
    return argv


def native_key_source(flavor: str) -> Path:
    if flavor == "arch":
        return NATIVE_GPG_KEY
    if flavor == "alpine":
        return NATIVE_ALPINE_PUB
    if flavor in ("debian", "kali"):
        return NATIVE_GPG_ASC
    if flavor in ("fedora", "opensuse"):
        return NATIVE_RPM_KEY
    if flavor == "void":
        return NATIVE_VOID_PLIST
    raise BuildError(f"unsupported native flavor: {flavor!r}")


def native_key_dest(flavor: str, stage: Path, repo_arch: str) -> Path:
    name = NATIVE_KEY_NAMES[flavor]
    if flavor == "alpine":
        return stage / repo_arch / name
    return stage / name


def native_install_key(flavor: str, stage: Path, repo_arch: str, log) -> None:
    source = native_key_source(flavor)
    dest = native_key_dest(flavor, stage, repo_arch)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, dest)
    os.chmod(dest, 0o644)
    if flavor == "arch":
        # Keep the armored form next to the binary key for humans; the
        # device only fetches peacock-native.gpg.
        asc = stage / "peacock-native.gpg.asc"
        shutil.copy2(NATIVE_GPG_ASC, asc)
        os.chmod(asc, 0o644)
    log_line(log, f"installed native key {dest.name}")


def native_key_pin(ports_root: Path, flavor: str) -> tuple[str, str]:
    config = load_toml(ports_root / "blueprints" / flavor / "configure.toml")
    native = config.get("native") or {}
    pin = str(native.get("key_sha256") or "").strip().lower()
    name = str(native.get("key_name") or "").strip()
    return pin, name


def native_verify_key_pin(
    flavor: str, stage: Path, repo_arch: str, ports_root: Path, log
) -> str:
    pin, configured_name = native_key_pin(ports_root, flavor)
    expected_name = NATIVE_KEY_NAMES[flavor]
    if configured_name and configured_name != expected_name:
        raise BuildError(
            f"{flavor} configure.toml names key {configured_name!r}, "
            f"but the publisher writes {expected_name!r}"
        )
    key = native_key_dest(flavor, stage, repo_arch)
    if not key.is_file():
        raise BuildError(f"native key was not staged: {key}")
    digest = sha256_file(key)
    if pin:
        if digest != pin:
            raise BuildError(
                f"native key digest mismatch for {flavor}: "
                f"published {digest}, blueprint pins {pin}"
            )
        log_line(log, f"verified {flavor} key pin {digest}")
    elif flavor == "void":
        raise BuildError(
            "Void requires a pinned native key: xbps has no HTTPS-only mode"
        )
    else:
        log_line(
            log,
            f"warning: {flavor} has no native key_sha256 pin; "
            "the device will trust the repo over HTTPS only",
        )
    return digest


def native_metadata_relpaths(
    flavor: str, stage: Path, repo_arch: str
) -> list[Path]:
    """Return metadata paths relative to the staging root."""
    key = NATIVE_KEY_NAMES[flavor]
    paths: list[Path] = []
    if flavor == "arch":
        for path in stage.iterdir():
            if path.name.startswith(("peacock-native.db", "peacock-native.files")):
                paths.append(path)
            elif path.name in (key, "peacock-native.gpg.asc"):
                paths.append(path)
    elif flavor == "alpine":
        paths.append(stage / repo_arch / "APKINDEX.tar.gz")
        paths.append(stage / repo_arch / key)
    elif flavor in ("debian", "kali"):
        for name in (
            "Packages", "Packages.gz", "Release", "Release.gpg", "InRelease", key,
        ):
            paths.append(stage / name)
    elif flavor in ("fedora", "opensuse"):
        repodata = stage / "repodata"
        if repodata.is_dir():
            paths.extend(sorted(p for p in repodata.rglob("*") if p.is_file()))
        paths.append(stage / key)
    elif flavor == "void":
        paths.append(stage / f"{repo_arch}-repodata")
        paths.append(stage / key)
    else:
        raise BuildError(f"unsupported native flavor: {flavor!r}")
    return [path.relative_to(stage) for path in paths if path.exists()]


def native_metadata_excludes(flavor: str, repo_arch: str) -> list[str]:
    """Anchored rsync exclude patterns for the metadata publish phase."""
    key = NATIVE_KEY_NAMES[flavor]
    if flavor == "arch":
        return [
            "/peacock-native.db*", "/peacock-native.files*",
            f"/{key}", "/peacock-native.gpg.asc",
        ]
    if flavor == "alpine":
        return [f"/{repo_arch}/APKINDEX.tar.gz", f"/{repo_arch}/{key}"]
    if flavor in ("debian", "kali"):
        return ["/Packages*", "/Release*", "/InRelease", f"/{key}"]
    if flavor in ("fedora", "opensuse"):
        return ["/repodata/", f"/{key}"]
    if flavor == "void":
        return [f"/{repo_arch}-repodata", f"/{key}"]
    raise BuildError(f"unsupported native flavor: {flavor!r}")


def publish_native(
    stage: Path,
    live: Path,
    metadata: list[Path],
    flavor: str,
    repo_arch: str,
    log,
) -> None:
    """Publish packages first, then metadata, then verify the bytes."""
    live.mkdir(parents=True, exist_ok=True)
    excludes: list[str] = []
    for pattern in native_metadata_excludes(flavor, repo_arch):
        excludes += ["--exclude", pattern]
    run_cmd(
        [
            "rsync", "-a", "--delay-updates", "--chmod=D755,F644",
            "--exclude", "*.bak*", *excludes,
            str(stage) + "/", str(live) + "/",
        ],
        log,
        timeout=3600,
    )
    if not metadata:
        raise BuildError("native publish has no metadata files")
    fd, list_path = tempfile.mkstemp(prefix="pkgd-native-", suffix=".files")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            for rel in metadata:
                fh.write(str(rel) + "\n")
        run_cmd(
            [
                "rsync", "-a", "--delay-updates", "--chmod=D755,F644",
                f"--files-from={list_path}",
                str(stage) + "/", str(live) + "/",
            ],
            log,
            timeout=600,
        )
    finally:
        try:
            os.unlink(list_path)
        except OSError:
            pass
    for rel in metadata:
        staged = stage / rel
        published = live / rel
        if not published.is_file():
            raise BuildError(f"published native metadata is missing: {rel}")
        if sha256_file(staged) != sha256_file(published):
            raise BuildError(f"published native metadata differs: {rel}")
    log_line(log, f"published native repo to {live}")


def native_chroot_run(root: Path, script: str, log, timeout: int | None = None) -> None:
    run_cmd(
        [
            "sudo", "chroot", str(root), "/bin/sh", "-c",
            "export PATH=/usr/sbin:/usr/bin:/sbin:/bin; " + script,
        ],
        log,
        timeout=timeout or BUILD_TIMEOUT,
    )


def native_chroot_path(root: Path, rel: str) -> Path:
    """Map an in-chroot absolute path to its host path under root."""
    return root / rel.lstrip("/")


def native_chroot_put(root: Path, source: Path, rel: str, log) -> None:
    dest = native_chroot_path(root, rel)
    run_cmd(["sudo", "rm", "-rf", str(dest)], log)
    run_cmd(["sudo", "mkdir", "-p", str(dest)], log)
    run_cmd(
        ["sudo", "rsync", "-a", str(source) + "/", str(dest) + "/"],
        log,
        timeout=1800,
    )


def native_chroot_put_file(
    root: Path, source: Path, rel: str, log, mode: str = "644"
) -> None:
    dest = native_chroot_path(root, rel)
    run_cmd(["sudo", "mkdir", "-p", str(dest.parent)], log)
    run_cmd(["sudo", "install", "-m", mode, str(source), str(dest)], log)


def native_chroot_get_dir(root: Path, rel: str, dest: Path, log) -> None:
    source = native_chroot_path(root, rel)
    run_cmd(["sudo", "rm", "-rf", str(dest)], log)
    run_cmd(["sudo", "mkdir", "-p", str(dest.parent)], log)
    run_cmd(["sudo", "rsync", "-a", str(source) + "/", str(dest) + "/"], log)
    run_cmd(
        ["sudo", "chown", "-R", f"{os.getuid()}:{os.getgid()}", str(dest)],
        log,
    )


def native_chroot_get_file(root: Path, rel: str, dest: Path, log) -> None:
    source = native_chroot_path(root, rel)
    run_cmd(["sudo", "mkdir", "-p", str(dest.parent)], log)
    run_cmd(["sudo", "cp", "-a", str(source), str(dest)], log)
    run_cmd(
        ["sudo", "chown", f"{os.getuid()}:{os.getgid()}", str(dest)],
        log,
    )


def native_gpg(args: list[str], log, timeout: int | None = None) -> None:
    env = base_env()
    env["GNUPGHOME"] = str(NATIVE_GPG)
    run_cmd(
        ["gpg", "--batch", "--yes", "--homedir", str(NATIVE_GPG), *args],
        log,
        env=env,
        timeout=timeout or 600,
    )


def native_sign_arch(artifacts: list[Path], log) -> None:
    for artifact in artifacts:
        sig = Path(str(artifact) + ".sig")
        if sig.exists():
            sig.unlink()
        native_gpg(
            ["--detach-sign", "--output", str(sig), str(artifact)], log
        )
        os.chmod(sig, 0o644)


def native_sign_rpm(
    flavor: str, build_arch: str, artifacts: list[Path], log
) -> None:
    if not artifacts:
        return
    root = native_rootfs(flavor, build_arch)
    if not root.is_dir():
        raise BuildError(f"native root missing for RPM signing: {root}")
    temp = f"/tmp/peacock-rpm-sign-{uuid.uuid4().hex[:10]}"
    native_chroot_run(
        root, f"rm -rf {temp} && mkdir -p {temp}/rpm {temp}/gpg", log
    )
    try:
        native_chroot_put(root, NATIVE_GPG, f"{temp}/gpg", log)
        native_chroot_run(root, f"chown -R 0:0 {temp}/gpg", log)
        for artifact in artifacts:
            native_chroot_put_file(
                root, artifact, f"{temp}/rpm/{artifact.name}", log
            )
        fpr = native_gpg_fpr()
        native_chroot_run(
            root,
            f"cd {temp}/rpm && GNUPGHOME={temp}/gpg "
            f"rpmsign --addsign "
            f"--define '_gpg_path {temp}/gpg' "
            f"--define '_gpg_name {fpr}' *.rpm",
            log,
            timeout=1800,
        )
        for artifact in artifacts:
            native_chroot_get_file(
                root, f"{temp}/rpm/{artifact.name}", artifact, log
            )
    finally:
        native_chroot_run(root, f"rm -rf {temp}", log)


def native_sign_void(
    build_arch: str, artifacts: list[Path], log
) -> None:
    if not artifacts:
        return
    root = native_rootfs("void", build_arch)
    if not root.is_dir():
        raise BuildError(f"native root missing for Void signing: {root}")
    temp = f"/tmp/peacock-void-sign-{uuid.uuid4().hex[:10]}"
    native_chroot_run(root, f"rm -rf {temp} && mkdir -p {temp}", log)
    try:
        native_chroot_put_file(
            root, NATIVE_VOID_KEY, f"{temp}/peacock-native.rsa", log, "600"
        )
        for artifact in artifacts:
            native_chroot_put_file(
                root, artifact, f"{temp}/{artifact.name}", log
            )
        native_chroot_run(
            root,
            f"cd {temp} && xbps-rindex -S "
            f"--privkey peacock-native.rsa "
            f"--signedby {shlex.quote(NATIVE_VOID_SIGNER)} *.xbps",
            log,
            timeout=1800,
        )
        for artifact in artifacts:
            native_chroot_get_file(
                root, f"{temp}/{artifact.name}", artifact, log
            )
            sig = Path(str(artifact) + ".sig2")
            native_chroot_get_file(
                root, f"{temp}/{artifact.name}.sig2", sig, log
            )
    finally:
        native_chroot_run(root, f"rm -rf {temp}", log)


def native_arch_metadata(stage: Path, log) -> None:
    # Drop both the current database and the legacy peacock.db* names so
    # repo-add rebuilds the index instead of carrying stale package entries.
    for path in list(stage.iterdir()):
        if path.name.startswith(
            ("peacock.db", "peacock.files",
             "peacock-native.db", "peacock-native.files")
        ):
            path.unlink()
    packages = sorted(stage.glob("*.pkg.tar.zst"))
    if not packages:
        raise BuildError("no Arch packages to index")
    env = base_env()
    env["GNUPGHOME"] = str(NATIVE_GPG)
    run_cmd(
        [
            "repo-add", "--nocolor", "--sign", "--key", native_gpg_fpr(),
            str(stage / "peacock-native.db.tar.gz"),
            *[str(p) for p in packages],
        ],
        log,
        env=env,
        timeout=1800,
    )
    # The database name must match the pacman section in mobile.sh
    # ([peacock-native]); pacman derives <section>.db from it.
    db_sig = stage / "peacock-native.db.tar.gz.sig"
    db_link = stage / "peacock-native.db.sig"
    if db_sig.is_file() and not db_link.exists():
        db_link.symlink_to(db_sig.name)
    if not (stage / "peacock-native.db").exists():
        raise BuildError("repo-add did not write peacock-native.db")
    if not db_sig.is_file():
        raise BuildError("repo-add did not sign peacock-native.db")


def native_alpine_metadata(
    stage: Path, repo_arch: str, build_arch: str, log
) -> None:
    root = native_rootfs("alpine", build_arch)
    if not root.is_dir():
        raise BuildError(f"native root missing for Alpine indexing: {root}")
    temp = f"/tmp/peacock-apk-index-{uuid.uuid4().hex[:10]}"
    native_chroot_run(root, f"rm -rf {temp} && mkdir -p {temp}/apks", log)
    try:
        for directory in (stage / repo_arch, stage / "noarch"):
            if not directory.is_dir():
                continue
            for package in sorted(directory.glob("*.apk")):
                native_chroot_put_file(
                    root, package, f"{temp}/apks/{package.name}", log
                )
        native_chroot_put_file(
            root, NATIVE_ALPINE_KEY, f"{temp}/peacock-native.rsa", log, "600"
        )
        native_chroot_put_file(
            root, NATIVE_ALPINE_PUB, f"{temp}/peacock-native.rsa.pub", log
        )
        native_chroot_run(
            root,
            f"cd {temp}/apks && apk index -o APKINDEX.tar.gz *.apk && "
            f"abuild-sign -k {temp}/peacock-native.rsa APKINDEX.tar.gz",
            log,
            timeout=1800,
        )
        native_chroot_get_file(
            root,
            f"{temp}/apks/APKINDEX.tar.gz",
            stage / repo_arch / "APKINDEX.tar.gz",
            log,
        )
    finally:
        native_chroot_run(root, f"rm -rf {temp}", log)


def _ar_members(path: Path):
    data = path.read_bytes()
    if not data.startswith(b"!<arch>\n"):
        raise BuildError(f"{path} is not an ar archive")
    offset = 8
    while offset + 60 <= len(data):
        header = data[offset:offset + 60]
        offset += 60
        name = header[:16].decode("ascii", "replace").strip()
        if name.endswith("/"):
            name = name[:-1]
        try:
            size = int(header[48:58].decode("ascii").strip() or "0")
        except ValueError as exc:
            raise BuildError(f"{path}: bad ar header") from exc
        payload = data[offset:offset + size]
        offset += size + (size % 2)
        yield name, payload


def deb_control(path: Path) -> str:
    """Extract the control stanza from a .deb without dpkg."""
    for name, payload in _ar_members(path):
        if not name.startswith("control.tar"):
            continue
        if name.endswith(".gz"):
            raw = gzip.decompress(payload)
        elif name.endswith(".xz"):
            raw = lzma.decompress(payload)
        elif name.endswith(".zst"):
            try:
                from compression import zstd  # type: ignore[attr-defined]

                raw = zstd.decompress(payload)
            except ImportError:
                proc = subprocess.run(
                    ["zstd", "-dc"],
                    input=payload,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                if proc.returncode != 0:
                    raise BuildError(f"{path}: cannot decompress control.tar.zst")
                raw = proc.stdout
        elif name.endswith(".tar"):
            raw = payload
        else:
            raise BuildError(f"{path}: unsupported control archive {name}")
        with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as archive:
            member = next(
                (
                    item for item in archive.getmembers()
                    if item.name in ("control", "./control")
                    or item.name.endswith("/control")
                ),
                None,
            )
            if member is None:
                raise BuildError(f"{path}: control.tar has no control file")
            handle = archive.extractfile(member)
            if handle is None:
                raise BuildError(f"{path}: cannot read control file")
            return handle.read().decode("utf-8", "replace")
    raise BuildError(f"{path}: no control.tar member")


def native_deb_metadata(
    stage: Path, repo_arch: str, flavor: str, channel: str, log
) -> None:
    packages = sorted(stage.glob("*.deb"))
    if not packages:
        raise BuildError("no Debian packages to index")
    stanzas: list[str] = []
    for package in packages:
        control = deb_control(package).rstrip("\n")
        stanzas.append(
            control
            + f"\nFilename: ./{package.name}"
            + f"\nSize: {package.stat().st_size}"
            + f"\nSHA256: {sha256_file(package)}\n"
        )
    packages_data = "\n".join(stanzas).encode("utf-8")
    (stage / "Packages").write_bytes(packages_data)
    (stage / "Packages.gz").write_bytes(gzip.compress(packages_data, mtime=0))

    def checksum_lines(algorithm: str) -> list[str]:
        lines = []
        for name in ("Packages", "Packages.gz"):
            data = (stage / name).read_bytes()
            digest = hashlib.new(algorithm, data).hexdigest()
            lines.append(f" {digest} {len(data)} {name}")
        return lines

    release = [
        "Origin: PeacockOS",
        "Label: PeacockOS Native",
        f"Suite: {channel}",
        f"Codename: {channel}",
        f"Date: {formatdate(usegmt=True)}",
        f"Architectures: {repo_arch}",
        "Components: main",
        f"Description: PeacockOS native packages for {flavor}",
        "MD5Sum:",
        *checksum_lines("md5"),
        "SHA256:",
        *checksum_lines("sha256"),
        "",
    ]
    (stage / "Release").write_text("\n".join(release), encoding="utf-8")
    native_gpg(
        ["--clearsign", "--output", str(stage / "InRelease"), str(stage / "Release")],
        log,
    )
    native_gpg(
        [
            "--armor", "--detach-sign",
            "--output", str(stage / "Release.gpg"), str(stage / "Release"),
        ],
        log,
    )


def native_rpm_metadata(
    stage: Path, flavor: str, build_arch: str, log
) -> None:
    root = native_rootfs(flavor, build_arch)
    if not root.is_dir():
        raise BuildError(f"native root missing for RPM indexing: {root}")
    temp = f"/tmp/peacock-rpm-index-{uuid.uuid4().hex[:10]}"
    native_chroot_run(root, f"rm -rf {temp} && mkdir -p {temp}/repo", log)
    try:
        native_chroot_put(root, stage, f"{temp}/repo", log)
        native_chroot_run(
            root, f"cd {temp}/repo && createrepo_c --update .", log, timeout=1800
        )
        native_chroot_get_dir(
            root, f"{temp}/repo/repodata", stage / "repodata", log
        )
    finally:
        native_chroot_run(root, f"rm -rf {temp}", log)
    repomd = stage / "repodata" / "repomd.xml"
    if not repomd.is_file():
        raise BuildError("createrepo_c did not write repodata/repomd.xml")
    native_gpg(
        [
            "--armor", "--detach-sign",
            "--output", str(repomd) + ".asc", str(repomd),
        ],
        log,
    )


def native_void_metadata(
    stage: Path, repo_arch: str, build_arch: str, log
) -> None:
    root = native_rootfs("void", build_arch)
    if not root.is_dir():
        raise BuildError(f"native root missing for Void indexing: {root}")
    temp = f"/tmp/peacock-void-index-{uuid.uuid4().hex[:10]}"
    native_chroot_run(root, f"rm -rf {temp} && mkdir -p {temp}/repo", log)
    try:
        native_chroot_put(root, stage, f"{temp}/repo", log)
        native_chroot_put_file(
            root, NATIVE_VOID_KEY, f"{temp}/peacock-native.rsa", log, "600"
        )
        native_chroot_run(
            root,
            f"cd {temp}/repo && xbps-rindex -a *.xbps && "
            f"xbps-rindex -s --privkey {temp}/peacock-native.rsa "
            f"--signedby {shlex.quote(NATIVE_VOID_SIGNER)} .",
            log,
            timeout=1800,
        )
        native_chroot_get_file(
            root,
            f"{temp}/repo/{repo_arch}-repodata",
            stage / f"{repo_arch}-repodata",
            log,
        )
    finally:
        native_chroot_run(root, f"rm -rf {temp}", log)


def build_native(job: dict, log, ports_root: Path | None = None) -> dict:
    ports_root = ports_root or PORTS
    flavor = job["flavor"]
    channel = job["channel"]
    repo_arch = job["arch"]
    target = job["target"]

    expected_arch = native_repo_arch(flavor)
    if repo_arch != expected_arch:
        raise BuildError(
            f"native {flavor} repo uses {expected_arch}, not {repo_arch}"
        )
    build_arch = native_build_arch(repo_arch)
    suffix = NATIVE_ARTIFACT_SUFFIXES[flavor]

    packages = native_port_packages(ports_root, flavor)
    if not packages:
        raise BuildError(f"no [native] packages found for {flavor}")
    selected = native_resolve_target(target, packages, suffix)
    names = [selected] if selected else sorted(packages)
    log_line(
        log,
        f"native build: flavor={flavor} repo_arch={repo_arch} "
        f"build_arch={build_arch} packages={', '.join(names)}",
    )

    build_dir = NATIVE_BUILD / flavor / repo_arch
    live = native_live_dir(flavor, channel, repo_arch)
    root = native_rootfs(flavor, build_arch)
    provisioned = False
    provision_key = "peacock-native.plist"
    if flavor == "void":
        provision_key = native_key_pin(ports_root, flavor)[1]
        provisioned = native_provision_void_repo(root, live, provision_key, log)

    def run_build() -> None:
        shutil.rmtree(build_dir, ignore_errors=True)
        build_dir.mkdir(parents=True, exist_ok=True)
        run_cmd(
            native_build_argv(ports_root, flavor, build_dir, names),
            log,
            env=base_env(ports_root),
            timeout=BUILD_TIMEOUT,
        )

    try:
        run_build()
    except BuildError:
        # A fresh worker has no native root yet, so the first job bootstraps
        # it inside build-native. If that job also needed a Peacock-built
        # dependency, provision the local repo now and retry once.
        if (
            flavor == "void"
            and not provisioned
            and native_provision_void_repo(root, live, provision_key, log)
        ):
            log_line(log, "retrying the native build with the local repo configured")
            run_build()
        else:
            raise

    artifacts = sorted(
        path
        for path in build_dir.iterdir()
        if path.is_file() and path.name.endswith(suffix)
    )
    if not artifacts:
        raise BuildError(f"build-native produced no {suffix} artifacts")
    built: dict[str, list[Path]] = {}
    for artifact in artifacts:
        owner = native_artifact_owner(artifact.name, packages, suffix)
        if owner is None:
            raise BuildError(
                f"cannot attribute native artifact {artifact.name!r} to a port"
            )
        built.setdefault(owner, []).append(artifact)
    missing = [name for name in names if name not in built]
    if missing:
        raise BuildError(
            "build-native did not produce package(s): " + ", ".join(missing)
        )

    if flavor == "arch":
        native_sign_arch(artifacts, log)
    elif flavor in ("fedora", "opensuse"):
        native_sign_rpm(flavor, build_arch, artifacts, log)
    elif flavor == "void":
        native_sign_void(build_arch, artifacts, log)

    stage = native_stage_dir(flavor, channel, repo_arch)
    stage.mkdir(parents=True, exist_ok=True)
    if live.is_dir():
        log_line(log, f"refreshing {stage} from {live}")
        run_cmd(
            [
                "rsync", "-a", "--delete", "--exclude", "*.bak*",
                str(live) + "/", str(stage) + "/",
            ],
            log,
            timeout=1800,
        )
    else:
        log_line(log, f"no live native tree at {live}; starting empty")
        shutil.rmtree(stage, ignore_errors=True)
        stage.mkdir(parents=True, exist_ok=True)

    keep: set[str] = set()
    for name, paths in built.items():
        noarch = packages[name]["noarch"]
        dest_dir = stage / "noarch" if flavor == "alpine" and noarch else stage
        dest_dir.mkdir(parents=True, exist_ok=True)
        for artifact in paths:
            dest = dest_dir / artifact.name
            shutil.copy2(artifact, dest)
            os.chmod(dest, 0o644)
            keep.add(dest.name)
            for extra in (".sig", ".sig2"):
                companion = Path(str(artifact) + extra)
                if companion.is_file():
                    dest_companion = Path(str(dest) + extra)
                    shutil.copy2(companion, dest_companion)
                    os.chmod(dest_companion, 0o644)
                    keep.add(dest_companion.name)

    for path in sorted(stage.rglob("*")):
        if not path.is_file() or path.name in keep:
            continue
        owner = native_artifact_owner(path.name, packages, suffix)
        if owner in built:
            path.unlink()
            log_line(log, f"pruned old artifact {path.relative_to(stage)}")

    native_install_key(flavor, stage, repo_arch, log)
    if flavor == "arch":
        native_arch_metadata(stage, log)
    elif flavor == "alpine":
        native_alpine_metadata(stage, repo_arch, build_arch, log)
    elif flavor in ("debian", "kali"):
        native_deb_metadata(stage, repo_arch, flavor, channel, log)
    elif flavor in ("fedora", "opensuse"):
        native_rpm_metadata(stage, flavor, build_arch, log)
    elif flavor == "void":
        native_void_metadata(stage, repo_arch, build_arch, log)

    key_digest = native_verify_key_pin(
        flavor, stage, repo_arch, ports_root, log
    )
    metadata = native_metadata_relpaths(flavor, stage, repo_arch)
    publish_native(stage, live, metadata, flavor, repo_arch, log)

    return {
        "kind": "native",
        "flavor": flavor,
        "channel": channel,
        "arch": repo_arch,
        "packages": sorted(built),
        "artifacts": sorted(
            artifact.name for paths in built.values() for artifact in paths
        ),
        "key": NATIVE_KEY_NAMES[flavor],
        "key_sha256": key_digest,
        "live_dir": str(live),
    }


def run_job(job: dict) -> None:
    job_id = job["id"]
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    log_path = LOG_DIR / f"job-{job_id}-{job['job_uuid']}.log"
    try:
        log = open(log_path, "a", encoding="utf-8")
    except OSError as exc:
        jobqueue.finish(job_id, ok=False, error=f"cannot open log: {exc}")
        return

    with log:
        jobqueue.set_log_path(job_id, str(log_path))
        ref = job.get("ref") or ""
        log_line(log, f"job {job['job_uuid']} kind={job['kind']} "
                      f"flavor={job['flavor'] or '-'} channel={job['channel']} "
                      f"arch={job['arch']} target={job['target'] or '(all)'} "
                      f"ref={ref or '(current checkout)'}")
        log_line(log, f"requested by {job['requested_by'] or '(unknown)'}")
        worktree: Path | None = None
        try:
            if job["kind"] not in ("feather", "native"):
                raise BuildError(f"unknown job kind: {job['kind']!r}")
            ports_root, worktree = prepare_ports_tree(job, log)
            if job["kind"] == "native":
                result = build_native(job, log, ports_root)
            else:
                result = build_feather(job, log, ports_root)
            log_line(log, "RESULT: success")
            jobqueue.finish(
                job_id,
                ok=True,
                log_path=str(log_path),
                result=json.dumps(result, sort_keys=True),
            )
            LOG.info("job %s succeeded", job["job_uuid"])
        except Exception as exc:  # noqa: BLE001 - record any failure in the job
            message = str(exc) or exc.__class__.__name__
            log_line(log, f"RESULT: failed: {message}")
            LOG.exception("job %s failed", job["job_uuid"])
            jobqueue.finish(
                job_id,
                ok=False,
                error=message[:4000],
                log_path=str(log_path),
            )
        finally:
            remove_ports_worktree(worktree, log)


def validate_layout() -> None:
    missing = []
    for path in (
        BIN / "peacock-feather",
        BIN / "ftr",
        BIN / "ftr-sign",
    ):
        if not os.access(path, os.X_OK):
            missing.append(str(path))
    if not os.access(NATIVE_BIN, os.X_OK):
        missing.append(str(NATIVE_BIN))
    for path in (
        GENMIRROR_SEC,
        HOME / ".config/peacock/config.json",
        NATIVE_CONFIG,
        NATIVE_GPG_KEY,
        NATIVE_GPG_ASC,
        NATIVE_RPM_KEY,
        NATIVE_ALPINE_KEY,
        NATIVE_ALPINE_PUB,
        NATIVE_VOID_KEY,
        NATIVE_VOID_PLIST,
    ):
        if not path.exists():
            missing.append(str(path))
    for arch in SANDBOX_ROOTFS_ARCHES:
        path = SANDBOX_ROOTFS_DIR / arch
        if not path.is_dir():
            missing.append(str(path))
    if not SANDBOX_CONFIG.is_file():
        missing.append(str(SANDBOX_CONFIG))
    if missing:
        raise SystemExit("missing required paths:\n  " + "\n  ".join(missing))
    if "/peacock/" not in str(FEATHER_WORK) + "/":
        raise SystemExit(
            f"PKGD_FEATHER_WORK={FEATHER_WORK} has no /peacock/ segment; "
            "the sandbox work dir requires one"
        )


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("PKGD_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    STATE.mkdir(parents=True, exist_ok=True)
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    (ROOT / "tmp").mkdir(parents=True, exist_ok=True)
    write_sandbox_config()
    write_native_config()
    validate_layout()
    jobqueue.init()

    lock_handle = open(LOCK_PATH, "w", encoding="utf-8")
    try:
        fcntl.flock(lock_handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit(f"another pkg-worker holds {LOCK_PATH}")

    stale = jobqueue.recover_stale()
    if stale:
        LOG.warning("marked %d interrupted job(s) as failed", stale)
    LOG.info(
        "pkg-worker ready; root=%s ports=%s live=%s db=%s",
        ROOT, PORTS, LIVE, jobqueue.DB_PATH,
    )
    LOG.info(
        "sandbox builds enabled; rootfs dir=%s (%s)",
        SANDBOX_ROOTFS_DIR,
        ", ".join(SANDBOX_ROOTFS_ARCHES),
    )

    while not STOP:
        job = jobqueue.claim_next()
        if job is None:
            time.sleep(POLL_SECONDS)
            continue
        LOG.info(
            "claimed job %s (%s %s/%s/%s target=%s)",
            job["job_uuid"], job["kind"], job["flavor"] or "-",
            job["channel"], job["arch"], job["target"] or "(all)",
        )
        run_job(job)

    LOG.info("pkg-worker stopped")


if __name__ == "__main__":
    main()
