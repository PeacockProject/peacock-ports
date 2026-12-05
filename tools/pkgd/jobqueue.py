#!/usr/bin/env python3
"""Shared SQLite queue for pkgd and pkg-worker.

pkgd (the container) inserts jobs and reads their status.  pkg-worker (the
host) claims one job at a time, runs the build, and records the result.  Both
processes open the same database file, so every mutation is a short
BEGIN IMMEDIATE transaction with a busy timeout.

The queue deliberately keeps the schema small and boring: one row per build
request, an active-job uniqueness rule for de-duplication, and a JSON result
blob that the worker can fill in once the artifacts are published.
"""

from __future__ import annotations

import os
import sqlite3
import uuid
from datetime import datetime, timezone

DB_PATH = os.environ.get("PKGD_DB", "/state/pkgd.sqlite")

CREATE_TABLE = """
CREATE TABLE IF NOT EXISTS jobs (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    job_uuid     TEXT    NOT NULL UNIQUE,
    kind         TEXT    NOT NULL CHECK (kind IN ('feather', 'native')),
    flavor       TEXT    NOT NULL DEFAULT '',
    channel      TEXT    NOT NULL,
    arch         TEXT    NOT NULL,
    target       TEXT    NOT NULL DEFAULT '',
    ref          TEXT    NOT NULL DEFAULT '',
    status       TEXT    NOT NULL DEFAULT 'queued'
                         CHECK (status IN ('queued', 'running', 'succeeded', 'failed')),
    requested_by TEXT    NOT NULL DEFAULT '',
    request_ip   TEXT    NOT NULL DEFAULT '',
    created_at   TEXT    NOT NULL,
    started_at   TEXT,
    finished_at  TEXT,
    log_path     TEXT    NOT NULL DEFAULT '',
    error        TEXT    NOT NULL DEFAULT '',
    result       TEXT    NOT NULL DEFAULT ''
);
"""

CREATE_ACTIVE_INDEX = """
-- At most one queued/running job for the same build target.  The daemon
-- reports the existing job instead of piling up duplicates when a maintainer
-- retries a request.
CREATE UNIQUE INDEX IF NOT EXISTS jobs_active_unique
    ON jobs(kind, flavor, channel, arch, target, ref)
    WHERE status IN ('queued', 'running');
"""

CREATE_CREATED_INDEX = """
CREATE INDEX IF NOT EXISTS jobs_created_idx ON jobs(created_at DESC);
"""

SCHEMA = CREATE_TABLE + CREATE_ACTIVE_INDEX + CREATE_CREATED_INDEX


def now_utc() -> str:
    """Return a compact UTC timestamp suitable for logs and JSON."""
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def connect() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=10.0, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 10000")
    conn.execute("PRAGMA journal_mode = WAL")
    conn.execute("PRAGMA synchronous = NORMAL")
    return conn


def _migrate_kind_check(conn: sqlite3.Connection) -> None:
    """Rebuild the jobs table when it only accepts the feather lane.

    Native jobs were removed in 7ff31a2; the native publisher is back and
    shares the same queue. Preserve every existing row while widening the
    CHECK constraint. ``_migrate_ref`` runs first so the legacy table always
    has the ref column by the time it is copied.
    """
    row = conn.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'jobs'"
    ).fetchone()
    if row is None or "'native'" in (row["sql"] or ""):
        return
    conn.execute("BEGIN IMMEDIATE")
    try:
        conn.execute("ALTER TABLE jobs RENAME TO jobs_legacy")
        conn.execute("DROP INDEX IF EXISTS jobs_active_unique")
        conn.execute("DROP INDEX IF EXISTS jobs_created_idx")
        conn.execute(CREATE_TABLE)
        conn.execute(CREATE_ACTIVE_INDEX)
        conn.execute(CREATE_CREATED_INDEX)
        conn.execute(
            """
            INSERT INTO jobs
                (id, job_uuid, kind, flavor, channel, arch, target, ref,
                 status, requested_by, request_ip, created_at, started_at,
                 finished_at, log_path, error, result)
            SELECT id, job_uuid, kind, flavor, channel, arch, target, ref,
                   status, requested_by, request_ip, created_at, started_at,
                   finished_at, log_path, error, result
              FROM jobs_legacy
            """
        )
        conn.execute("DROP TABLE jobs_legacy")
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise


def _migrate_ref(conn: sqlite3.Connection) -> None:
    """Add the build ref column and include it in the active-job key.

    Jobs created before ref pinning keep ``ref = ''`` and therefore dedupe
    exactly as they did before.
    """
    columns = {row["name"] for row in conn.execute("PRAGMA table_info(jobs)")}
    if "ref" not in columns:
        conn.execute("ALTER TABLE jobs ADD COLUMN ref TEXT NOT NULL DEFAULT ''")
    row = conn.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'jobs_active_unique'"
    ).fetchone()
    if row is not None and "ref" not in (row["sql"] or ""):
        conn.execute("DROP INDEX jobs_active_unique")
        conn.execute(CREATE_ACTIVE_INDEX)


def init() -> None:
    parent = os.path.dirname(os.path.abspath(DB_PATH))
    if parent:
        os.makedirs(parent, exist_ok=True)
    conn = connect()
    try:
        conn.executescript(SCHEMA)
        _migrate_ref(conn)
        _migrate_kind_check(conn)
        conn.execute("PRAGMA user_version = 4")
    finally:
        conn.close()


def _row(row: sqlite3.Row | None) -> dict | None:
    return dict(row) if row is not None else None


def enqueue(
    *,
    kind: str,
    flavor: str,
    channel: str,
    arch: str,
    target: str,
    requested_by: str,
    request_ip: str,
    ref: str = "",
) -> tuple[dict, bool]:
    """Insert a job, or return the matching active job.

    Returns ``(job, created)``.  The check and insert share one IMMEDIATE
    transaction so two concurrent UPDATE requests cannot create duplicates.
    """
    if kind not in ("feather", "native"):
        raise ValueError(f"unsupported job kind: {kind!r}")
    conn = connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        existing = conn.execute(
            """
            SELECT * FROM jobs
             WHERE kind = ? AND flavor = ? AND channel = ? AND arch = ?
               AND target = ? AND ref = ? AND status IN ('queued', 'running')
             ORDER BY id LIMIT 1
            """,
            (kind, flavor, channel, arch, target, ref),
        ).fetchone()
        if existing is not None:
            conn.execute("COMMIT")
            return dict(existing), False

        job_uuid = str(uuid.uuid4())
        cur = conn.execute(
            """
            INSERT INTO jobs
                (job_uuid, kind, flavor, channel, arch, target, ref, status,
                 requested_by, request_ip, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?, ?)
            """,
            (job_uuid, kind, flavor, channel, arch, target, ref,
             requested_by, request_ip, now_utc()),
        )
        row = conn.execute(
            "SELECT * FROM jobs WHERE id = ?", (cur.lastrowid,)
        ).fetchone()
        conn.execute("COMMIT")
        return dict(row), True
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()


def claim_next() -> dict | None:
    """Claim the oldest queued job.  Only one worker is expected."""
    conn = connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        row = conn.execute(
            "SELECT * FROM jobs WHERE status = 'queued' ORDER BY id LIMIT 1"
        ).fetchone()
        if row is None:
            conn.execute("COMMIT")
            return None
        conn.execute(
            "UPDATE jobs SET status = 'running', started_at = ? WHERE id = ? AND status = 'queued'",
            (now_utc(), row["id"]),
        )
        row = conn.execute(
            "SELECT * FROM jobs WHERE id = ?", (row["id"],)
        ).fetchone()
        conn.execute("COMMIT")
        return dict(row)
    except Exception:
        try:
            conn.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        conn.close()


def finish(
    job_id: int,
    *,
    ok: bool,
    error: str = "",
    log_path: str = "",
    result: str = "",
) -> None:
    conn = connect()
    try:
        conn.execute(
            """
            UPDATE jobs
               SET status = ?, finished_at = ?, error = ?,
                   log_path = CASE WHEN ? <> '' THEN ? ELSE log_path END,
                   result = ?
             WHERE id = ?
            """,
            ("succeeded" if ok else "failed", now_utc(), error,
             log_path, log_path, result, job_id),
        )
    finally:
        conn.close()


def set_log_path(job_id: int, path: str) -> None:
    """Record the worker's log file as soon as it is opened.

    ``finish`` also sets the path, but doing it up front lets a maintainer tail
    the log of a job that is still running (or that was interrupted).
    """
    conn = connect()
    try:
        conn.execute(
            "UPDATE jobs SET log_path = ? WHERE id = ?",
            (path, job_id),
        )
    finally:
        conn.close()


def recover_stale() -> int:
    """Fail jobs left running by a previous worker process."""
    conn = connect()
    try:
        cur = conn.execute(
            """
            UPDATE jobs
               SET status = 'failed', finished_at = ?,
                   error = 'worker restarted before the job completed'
             WHERE status = 'running'
            """,
            (now_utc(),),
        )
        return cur.rowcount
    finally:
        conn.close()


def get(job_uuid: str) -> dict | None:
    conn = connect()
    try:
        return _row(conn.execute(
            "SELECT * FROM jobs WHERE job_uuid = ?", (job_uuid,)
        ).fetchone())
    finally:
        conn.close()


def list_jobs(limit: int = 20, status: str | None = None) -> list[dict]:
    conn = connect()
    try:
        if status:
            rows = conn.execute(
                "SELECT * FROM jobs WHERE status = ? ORDER BY id DESC LIMIT ?",
                (status, limit),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM jobs ORDER BY id DESC LIMIT ?", (limit,)
            ).fetchall()
        return [dict(r) for r in rows]
    finally:
        conn.close()


def counts() -> dict[str, int]:
    conn = connect()
    try:
        rows = conn.execute(
            "SELECT status, COUNT(*) AS n FROM jobs GROUP BY status"
        ).fetchall()
        return {r["status"]: r["n"] for r in rows}
    finally:
        conn.close()


def health() -> bool:
    try:
        conn = connect()
        try:
            conn.execute("SELECT 1").fetchone()
            return True
        finally:
            conn.close()
    except sqlite3.Error:
        return False
