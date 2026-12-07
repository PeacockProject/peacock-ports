#!/usr/bin/env python3
"""pkgd — authenticated package rebuild endpoint for genmirror.

Maintainers send a literal ``UPDATE`` request to a package URL:

    curl -X UPDATE -H "Authorization: Bearer <authentik-token>" \\
        https://genmirror.peacockos.org/edge/aarch64/

The request is authenticated against Authentik's ``/api/v3/core/users/me/``
endpoint and the caller must be a member of ``peacock-maintainers``.  A valid
request is written to a small SQLite queue; the host-side ``pkg-worker``
claims it, builds and signs the artifacts, and publishes them back into the
Caddy-served tree.

The daemon never builds anything and never sees a signing key.  It only
authorises, validates the target path, and enqueues.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import signal
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import jobqueue

LOG = logging.getLogger("pkgd")

AUTHENTIK_URL = os.environ.get(
    "AUTHENTIK_URL", "http://authentik-server:9000"
).rstrip("/")
GROUP_NAME = os.environ.get("PKGD_GROUP", "peacock-maintainers")
GROUP_ID = os.environ.get(
    "PKGD_GROUP_ID", "29efe3cf-6c0f-4de1-b627-1bed5bf9c185"
).replace("-", "").lower()
AUTH_CACHE_SECONDS = int(os.environ.get("PKGD_AUTH_CACHE_SECONDS", "60"))
MAX_BODY = int(os.environ.get("PKGD_MAX_BODY", "4096"))
LISTEN = os.environ.get("PKGD_LISTEN", "0.0.0.0:8080")
# The worker writes host-absolute log paths into the shared database while
# the container mounts the same tree at /state. Map the host prefix back to
# the container mount before reading a job log.
LOG_HOST_ROOT = os.environ.get(
    "PKGD_LOG_HOST_ROOT", "/home/tiel/peacock/peacock-builder/state"
).rstrip("/")
LOG_ROOT = os.environ.get("PKGD_LOG_ROOT", "/state").rstrip("/")

# One active device channel. The old peacock/stable trees stay on disk as
# read-only legacy so already-flashed images keep working, but pkgd only
# accepts new work for edge.
CHANNELS = {"edge"}
# Native repos are published per flavor. The arch in the URL is the package
# manager's spelling (Debian and Kali use arm64); the worker maps it back to
# the builder's aarch64.
NATIVE_REPO_ARCH = {
    "arch": "aarch64",
    "alpine": "aarch64",
    "debian": "arm64",
    "kali": "arm64",
    "fedora": "aarch64",
    "opensuse": "aarch64",
    "void": "aarch64",
}
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,31}$")
TARGET_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+~-]{0,254}$")
PACKAGE_RE = re.compile(r"^[a-z0-9][a-z0-9._+-]{0,127}$")
REF_RE = re.compile(r"^[0-9a-fA-F]{7,40}$")
JOB_UUID_RE = re.compile(r"^[0-9a-fA-F-]{36}$")


class BadRequest(Exception):
    def __init__(self, status: int, error: str, detail: str):
        super().__init__(detail)
        self.status = status
        self.error = error
        self.detail = detail


class AuthCache:
    """Small positive/forbidden cache so a burst of requests does not hammer
    Authentik.  Invalid tokens are never cached."""

    def __init__(self, ttl: int):
        self.ttl = ttl
        self._lock = threading.Lock()
        self._entries: dict[str, tuple[float, tuple]] = {}

    def get(self, key: str):
        now = time.monotonic()
        with self._lock:
            entry = self._entries.get(key)
            if entry is None:
                return None
            expires, value = entry
            if expires <= now:
                self._entries.pop(key, None)
                return None
            return value

    def put(self, key: str, value: tuple) -> None:
        if self.ttl <= 0:
            return
        with self._lock:
            if len(self._entries) > 2048:
                cutoff = time.monotonic()
                for k, (expires, _) in list(self._entries.items()):
                    if expires <= cutoff:
                        self._entries.pop(k, None)
            self._entries[key] = (time.monotonic() + self.ttl, value)


AUTH_CACHE = AuthCache(AUTH_CACHE_SECONDS)


def _authentik_me(token: str):
    """Return ``(user, status, detail)`` for an Authentik API token.

    ``status`` is 200 for a valid user, 401 for an invalid/expired token,
    403 for a valid token whose account may not rebuild packages, and 503
    when Authentik itself cannot be reached.
    """
    req = urllib.request.Request(
        AUTHENTIK_URL + "/api/v3/core/users/me/",
        headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/json",
            "User-Agent": "peacock-pkgd/1",
        },
        method="GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            raw = resp.read(1 << 20)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            return None, 401, "invalid or expired API token"
        LOG.warning("authentik /users/me returned HTTP %s", exc.code)
        return None, 503, "Authentik returned an error"
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        LOG.warning("authentik unreachable: %s", exc)
        return None, 503, "could not reach Authentik"

    try:
        payload = json.loads(raw)
    except ValueError:
        LOG.warning("authentik /users/me returned non-JSON")
        return None, 503, "Authentik returned an invalid response"

    user = payload.get("user") if isinstance(payload, dict) else None
    if not isinstance(user, dict):
        LOG.warning("authentik /users/me response has no user object")
        return None, 503, "Authentik returned an invalid response"
    if not user.get("is_active", False):
        return None, 403, "account is inactive"

    names: set[str] = set()
    ids: set[str] = set()
    for group in user.get("groups") or []:
        if not isinstance(group, dict):
            continue
        name = group.get("name")
        if isinstance(name, str):
            names.add(name)
        pk = group.get("pk")
        if isinstance(pk, str):
            ids.add(pk.replace("-", "").lower())

    if GROUP_NAME not in names and GROUP_ID not in ids:
        return None, 403, f"account is not in {GROUP_NAME}"

    return {
        "username": user.get("username", ""),
        "pk": user.get("pk"),
        "groups": sorted(names),
    }, 200, ""


def authenticate_token(token: str):
    digest = hashlib.sha256(token.encode("utf-8", "replace")).hexdigest()
    cached = AUTH_CACHE.get(digest)
    if cached is not None:
        return cached
    result = _authentik_me(token)
    if result[1] in (200, 403):
        AUTH_CACHE.put(digest, result)
    return result


def _clean_segments(path: str) -> list[str]:
    raw = urllib.parse.urlsplit(path).path
    if not raw.startswith("/"):
        raise BadRequest(400, "bad_path", "path must be absolute")
    if "\x00" in raw:
        raise BadRequest(400, "bad_path", "NUL in path")
    parts = raw.split("/")[1:]
    if parts and parts[-1] == "":
        parts.pop()
    out: list[str] = []
    for part in parts:
        if part == "":
            raise BadRequest(400, "bad_path", "empty path segment")
        part = urllib.parse.unquote(part)
        if (
            "/" in part
            or "\\" in part
            or "\x00" in part
            or part in (".", "..")
        ):
            raise BadRequest(400, "bad_path", "invalid path segment")
        out.append(part)
    return out


def _check_slug(value: str, label: str) -> None:
    if not SLUG_RE.fullmatch(value):
        raise BadRequest(422, "invalid_target", f"invalid {label}: {value!r}")


def _check_target(value: str) -> str:
    if not TARGET_RE.fullmatch(value):
        raise BadRequest(422, "invalid_target", f"invalid package name: {value!r}")
    return value


def _feather_target(target: str) -> str:
    if target == "" or target in ("index.toml", "index.toml.sig"):
        return ""
    if target.endswith(".feather.sig"):
        target = target[:-4]
    if target.endswith(".feather"):
        return _check_target(target)
    # A bare package name asks the worker to build the port's current version
    # even when no archive exists yet. This is how a brand-new tool or the
    # first image for a device is bootstrapped through the same queue.
    if PACKAGE_RE.fullmatch(target):
        return target
    raise BadRequest(
        422,
        "invalid_target",
        "feather targets are .feather packages, package names, index.toml, or a directory",
    )


def _native_target(target: str) -> str:
    if target == "":
        return ""
    # A bare package name rebuilds one package. An archive filename is also
    # accepted so a maintainer can send UPDATE to the published artifact.
    if PACKAGE_RE.fullmatch(target) or TARGET_RE.fullmatch(target):
        return target
    raise BadRequest(
        422,
        "invalid_target",
        "native targets are package names or artifact filenames",
    )


def _check_ref(value) -> str:
    if value in (None, ""):
        return ""
    if not isinstance(value, str) or not REF_RE.fullmatch(value):
        raise BadRequest(
            422,
            "invalid_ref",
            "ref must be a 7-40 character hexadecimal commit id",
        )
    return value.lower()


def parse_package_path(path: str) -> tuple[str, str, str, str, str]:
    """Return ``(kind, flavor, channel, arch, target)``.

    Feather: ``/<channel>/<arch>/[package]``
    Native:  ``/native/<flavor>/<channel>/<arch>/[package]``
    """
    parts = _clean_segments(path)
    if not parts:
        raise BadRequest(404, "not_found", "no package path")

    if parts[0] == "native":
        if len(parts) not in (4, 5):
            raise BadRequest(
                404,
                "not_found",
                "native paths are /native/<flavor>/<channel>/<arch>/[package]",
            )
        _, flavor, channel, arch = parts[:4]
        target = parts[4] if len(parts) == 5 else ""
        _check_slug(flavor, "flavor")
        _check_slug(channel, "channel")
        _check_slug(arch, "arch")
        if flavor not in NATIVE_REPO_ARCH:
            raise BadRequest(
                422,
                "unsupported_flavor",
                f"unsupported native flavor: {flavor}",
            )
        if channel not in CHANNELS:
            raise BadRequest(
                422, "unsupported_channel", f"unsupported channel: {channel}"
            )
        expected = NATIVE_REPO_ARCH[flavor]
        if arch != expected:
            raise BadRequest(
                422,
                "unsupported_arch",
                f"native {flavor} repo uses {expected}, not {arch}",
            )
        return "native", flavor, channel, arch, _native_target(target)

    if len(parts) not in (2, 3):
        raise BadRequest(
            404,
            "not_found",
            "feather paths are /<channel>/<arch>/[package]",
        )
    channel, arch = parts[0], parts[1]
    target = parts[2] if len(parts) == 3 else ""
    _check_slug(channel, "channel")
    _check_slug(arch, "arch")
    if channel not in CHANNELS:
        raise BadRequest(422, "unsupported_channel", f"unsupported channel: {channel}")
    return "feather", "", channel, arch, _feather_target(target)


def _log_candidates(path: str) -> list[str]:
    """Return the log path as seen by this process, container mount first."""
    candidates = [path]
    prefix = LOG_HOST_ROOT + "/"
    if LOG_HOST_ROOT and LOG_ROOT and path.startswith(prefix):
        candidates.insert(0, LOG_ROOT + path[len(LOG_HOST_ROOT):])
    return candidates


def _read_log_tail(path: str, max_lines: int = 80, max_bytes: int = 65536) -> list[str]:
    if not path:
        return []
    for candidate in _log_candidates(path):
        try:
            with open(candidate, "rb") as f:
                f.seek(0, os.SEEK_END)
                size = f.tell()
                f.seek(max(0, size - max_bytes))
                data = f.read().decode("utf-8", "replace")
        except OSError:
            continue
        return data.splitlines()[-max_lines:]
    return []


def job_json(job: dict, include_log: bool = False) -> dict:
    result = None
    if job.get("result"):
        try:
            result = json.loads(job["result"])
        except ValueError:
            result = job["result"]
    out = {
        "id": job["id"],
        "uuid": job["job_uuid"],
        "kind": job["kind"],
        "flavor": job["flavor"] or None,
        "channel": job["channel"],
        "arch": job["arch"],
        "target": job["target"] or None,
        "ref": job.get("ref") or None,
        "status": job["status"],
        "requested_by": job["requested_by"],
        "created_at": job["created_at"],
        "started_at": job["started_at"],
        "finished_at": job["finished_at"],
        "error": job["error"] or None,
        "result": result,
        "log_available": bool(job.get("log_path")),
        "status_url": "/_update/jobs/" + job["job_uuid"],
    }
    if include_log:
        out["log"] = _read_log_tail(job.get("log_path", ""))
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "pkgd/1"
    sys_version = ""

    # -- plumbing -----------------------------------------------------
    def log_message(self, fmt: str, *args) -> None:
        LOG.info("%s %s", self.address_string(), fmt % args)

    def _send_json(self, status: int, payload: dict, headers: dict | None = None) -> None:
        body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        if headers:
            for key, value in headers.items():
                self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def _bearer(self) -> str | None:
        header = self.headers.get("Authorization", "").strip()
        if not header.lower().startswith("bearer "):
            return None
        token = header[7:].strip()
        if not token or len(token) > 1024:
            return None
        return token

    def _require_auth(self) -> dict | None:
        token = self._bearer()
        if token is None:
            self._send_json(
                401,
                {"error": "unauthorized", "detail": "missing Bearer token"},
                {"WWW-Authenticate": 'Bearer realm="peacock"'},
            )
            return None
        user, status, detail = authenticate_token(token)
        if status == 200:
            return user
        if status == 401:
            self._send_json(
                401,
                {"error": "unauthorized", "detail": detail},
                {"WWW-Authenticate": 'Bearer realm="peacock"'},
            )
        elif status == 403:
            self._send_json(403, {"error": "forbidden", "detail": detail})
        else:
            self._send_json(
                503,
                {"error": "auth_unavailable", "detail": "could not reach Authentik"},
            )
        return None

    def _read_json_body(self) -> dict:
        """Read an optional small JSON body of request options.

        The only accepted option today is ``ref``: the exact commit the
        worker must check out before building. An empty body means "use the
        worker's current checkout".
        """
        if self.headers.get("Transfer-Encoding"):
            raise BadRequest(
                411, "length_required", "chunked bodies are not supported"
            )
        length = self.headers.get("Content-Length")
        if not length:
            return {}
        try:
            n = int(length)
        except ValueError:
            raise BadRequest(400, "bad_request", "invalid Content-Length")
        if n < 0 or n > MAX_BODY:
            raise BadRequest(413, "body_too_large", f"limit is {MAX_BODY} bytes")
        raw = self.rfile.read(n) if n else b""
        if not raw.strip():
            return {}
        try:
            payload = json.loads(raw)
        except ValueError:
            raise BadRequest(400, "bad_request", "body must be a JSON object")
        if not isinstance(payload, dict):
            raise BadRequest(400, "bad_request", "body must be a JSON object")
        unknown = sorted(set(payload) - {"ref"})
        if unknown:
            raise BadRequest(
                422,
                "unknown_option",
                "unknown request option(s): " + ", ".join(unknown),
            )
        return payload

    # -- HTTP methods -------------------------------------------------
    def do_UPDATE(self) -> None:
        try:
            payload = self._read_json_body()
            user = self._require_auth()
            if user is None:
                return
            kind, flavor, channel, arch, target = parse_package_path(self.path)
            ref = _check_ref(payload.get("ref"))
            job, created = jobqueue.enqueue(
                kind=kind,
                flavor=flavor,
                channel=channel,
                arch=arch,
                target=target,
                requested_by=user.get("username", ""),
                request_ip=self.client_address[0],
                ref=ref,
            )
            status = 202 if created else 200
            self._send_json(
                status,
                {
                    "job": job_json(job),
                    "deduplicated": not created,
                },
                {"Location": "/_update/jobs/" + job["job_uuid"]},
            )
        except BadRequest as exc:
            self._send_json(exc.status, {"error": exc.error, "detail": exc.detail})
        except Exception:
            LOG.exception("UPDATE %s failed", self.path)
            self._send_json(500, {"error": "internal_error"})

    def do_GET(self) -> None:
        try:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            if path in ("/_update/health", "/_update/health/"):
                ok = jobqueue.health()
                self._send_json(
                    200 if ok else 503,
                    {"status": "ok" if ok else "error", "db": "ok" if ok else "error"},
                )
                return

            if path in ("/_update/whoami", "/_update/whoami/"):
                user = self._require_auth()
                if user is not None:
                    self._send_json(200, {"user": user})
                return

            if path in ("/_update/jobs", "/_update/jobs/"):
                user = self._require_auth()
                if user is None:
                    return
                query = urllib.parse.parse_qs(parsed.query)
                try:
                    limit = int(query.get("limit", ["20"])[0])
                except ValueError:
                    limit = 20
                limit = max(1, min(limit, 100))
                status = query.get("status", [""])[0]
                if status and status not in ("queued", "running", "succeeded", "failed"):
                    raise BadRequest(422, "invalid_status", "unknown status filter")
                jobs = jobqueue.list_jobs(limit=limit, status=status or None)
                self._send_json(
                    200,
                    {
                        "jobs": [job_json(j) for j in jobs],
                        "counts": jobqueue.counts(),
                    },
                )
                return

            match = re.fullmatch(r"/_update/jobs/([0-9a-fA-F-]{36})/?", path)
            if match:
                user = self._require_auth()
                if user is None:
                    return
                job = jobqueue.get(match.group(1))
                if job is None:
                    self._send_json(404, {"error": "not_found", "detail": "no such job"})
                    return
                query = urllib.parse.parse_qs(parsed.query)
                include_log = query.get("log", ["0"])[0].lower() in ("1", "true", "yes")
                self._send_json(200, {"job": job_json(job, include_log=include_log)})
                return

            self._send_json(
                404,
                {
                    "error": "not_found",
                    "detail": "send UPDATE to a package URL, or GET /_update/jobs",
                },
            )
        except BadRequest as exc:
            self._send_json(exc.status, {"error": exc.error, "detail": exc.detail})
        except Exception:
            LOG.exception("GET %s failed", self.path)
            self._send_json(500, {"error": "internal_error"})

    def _method_not_allowed(self) -> None:
        self._send_json(
            405,
            {"error": "method_not_allowed", "detail": "use UPDATE or GET"},
            {"Allow": "UPDATE, GET"},
        )

    do_POST = _method_not_allowed
    do_PUT = _method_not_allowed
    do_PATCH = _method_not_allowed
    do_DELETE = _method_not_allowed
    do_HEAD = _method_not_allowed


def _split_listen(value: str) -> tuple[str, int]:
    if value.startswith("["):
        host, _, port = value[1:].partition("]:")
        return host, int(port)
    host, _, port = value.rpartition(":")
    if not host:
        host = "0.0.0.0"
    return host, int(port)


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("PKGD_LOG_LEVEL", "INFO"),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    jobqueue.init()
    host, port = _split_listen(LISTEN)
    server = ThreadingHTTPServer((host, port), Handler)
    server.daemon_threads = True

    def stop(*_args):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    LOG.info(
        "pkgd listening on %s:%s; group=%s (%s); db=%s",
        host, port, GROUP_NAME, GROUP_ID, jobqueue.DB_PATH,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()
        LOG.info("pkgd stopped")


if __name__ == "__main__":
    main()
