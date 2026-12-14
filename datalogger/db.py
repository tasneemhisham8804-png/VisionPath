"""
VisionPath on-device database (SQLite). Standard library only.

Usage:
    from datalogger.db import open_db, start_session
    conn = open_db("data/visionpath.db")          # creates the file and tables if missing
    session_id = start_session(conn, user_id=1)    # one row per run of the device

Versions (PRAGMA user_version): 0 = a file made before v3 (or a new file), 3 = v3.
open_db() upgrades an older file once, in one transaction, after saving a copy of it
next to it (<name>.v2-backup.db). A file from newer code is refused.
"""

import sqlite3
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

SCHEMA_FILE = Path(__file__).with_name("schema_sqlite.sql")
DB_VERSION = 3                      # PRAGMA user_version of a v3 database
MIN_SQLITE = (3, 37, 0)             # STRICT tables

# The tables of the on-device database; the uploaded ones carry uuid / synced_at / row_version.
TABLES = ("sessions", "obstacles", "faults", "alerts", "location_logs", "emergency_events",
          "wellbeing_checks", "blackbox_snapshots", "performance_metrics", "routes", "place_memory",
          "landmark_matches", "device_status")
SYNCED_TABLES = ("sessions", "routes", "place_memory", "faults", "obstacles", "alerts", "location_logs",
                 "wellbeing_checks", "blackbox_snapshots", "landmark_matches", "device_status")


# --------------------------------------------------------------------------
# Time helpers
# Every timestamp in the database is UTC text: 2026-10-10T13:30:00.123Z
# Contract messages carry t_mono_ns (time.monotonic_ns() on the Pi). A session
# stores the wall clock and the monotonic clock taken at the same moment, so
# any t_mono_ns of that session converts to UTC.
# --------------------------------------------------------------------------
def to_utc_text(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def utc_now() -> str:
    """Current time in the text format used in every table."""
    return to_utc_text(datetime.now(timezone.utc))


def parse_utc_text(text: str) -> datetime:
    return datetime.fromisoformat(text.replace("Z", "+00:00"))


def mono_to_utc(started_at: str, monotonic_start_s: float, t_mono_ns: int) -> str:
    """Convert a contract t_mono_ns to UTC text, using the session's clock anchor."""
    offset_s = t_mono_ns / 1e9 - monotonic_start_s
    return to_utc_text(parse_utc_text(started_at) + timedelta(seconds=offset_s))


# --------------------------------------------------------------------------
# Connection
# --------------------------------------------------------------------------
def open_db(path) -> sqlite3.Connection:
    """
    Open (or create) the database, make sure every table exists, and upgrade an older file.

    - foreign_keys = ON : SQLite ignores foreign keys unless this is set on every connection.
    - journal_mode = WAL: the logger keeps writing while another process reads,
                          and a power cut does not corrupt the file.
    - synchronous = NORMAL: safe with WAL and much faster on an SD card than FULL.
    """
    if sqlite3.sqlite_version_info < MIN_SQLITE:
        raise RuntimeError(f"SQLite {sqlite3.sqlite_version} is too old: STRICT tables need 3.37 or newer")
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)

    conn = sqlite3.connect(path)
    conn.row_factory = sqlite3.Row          # rows behave like dicts: row["session_id"]
    conn.execute("PRAGMA journal_mode = WAL")
    conn.execute("PRAGMA synchronous = NORMAL")
    try:
        migrate(conn, backup_to=path.with_name(path.stem + ".v2-backup.db"))
    except Exception:
        conn.close()
        raise
    conn.execute("PRAGMA foreign_keys = ON")
    return conn


def db_version(conn) -> int:
    return conn.execute("PRAGMA user_version").fetchone()[0]


def migrate(conn, backup_to=None) -> str:
    """Bring the file to v3. Returns 'created', 'upgraded' or 'current'."""
    version = db_version(conn)
    if version > DB_VERSION:
        raise RuntimeError(f"this database is v{version}, newer than this code (v{DB_VERSION}): pull the latest code")
    has_tables = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sessions'").fetchone() is not None
    schema = SCHEMA_FILE.read_text(encoding="utf-8")
    if version == DB_VERSION or not has_tables:
        conn.executescript(schema)                     # IF NOT EXISTS everywhere: safe on every open
        conn.execute(f"PRAGMA user_version = {DB_VERSION}")
        conn.commit()
        return "current" if version == DB_VERSION else "created"
    if backup_to is not None:
        backup = sqlite3.connect(backup_to)
        with backup:
            conn.backup(backup)
        backup.close()
    _upgrade_v2(conn, schema)
    return "upgraded"


def _statements(script: str):
    """Split a script into complete statements (CREATE TRIGGER ... END; stays in one piece)."""
    buf = ""
    for line in script.splitlines(keepends=True):
        buf += line
        if sqlite3.complete_statement(buf):
            if buf.strip() and not all(l.strip().startswith("--") or not l.strip() for l in buf.splitlines()):
                yield buf
            buf = ""


def _columns(conn, table) -> list[str]:
    return [r[1] for r in conn.execute(f"PRAGMA table_xinfo({table})") if r[6] in (0, 1)]   # not generated


# v2 -> v3: new columns filled from old ones (expressions over the old row, alias o)
_V2_FILL = {
    "device_status": {"synced_at": "o.uploaded_at"},
    "location_logs": {"for_upload": "1", "valid": "CASE WHEN o.lat IS NOT NULL THEN 1 END"},
    "place_memory": {
        "east_m": "o.rel_x_m", "north_m": "o.rel_y_m",
        "hazard": "CASE o.place_type WHEN 'stairs' THEN 'step' END",
        "position_source": "CASE o.position_source WHEN 'vio' THEN 'dead_reckoning' ELSE o.position_source END",
        "user_id": "(SELECT r.user_id FROM routes__v2 AS r WHERE r.route_id = o.route_id)"},
    "landmark_matches": {
        "similarity": "CASE WHEN o.distance IS NULL THEN NULL ELSE MAX(0.0, MIN(1.0, 1.0 - o.distance)) END"},
    "emergency_events": {
        "event_uid": "'legacy-' || o.event_id",
        "trigger_type": "CASE o.trigger_type WHEN 'ambulance_button' THEN 'button' WHEN 'contact_button' THEN 'button' "
                        "WHEN 'critical_battery' THEN 'battery_critical' ELSE o.trigger_type END",
        "call_choice": "CASE o.trigger_type WHEN 'ambulance_button' THEN 'ambulance' "
                       "WHEN 'contact_button' THEN 'caregiver' END",
        "cancelled_at": "CASE WHEN o.status = 'cancelled' THEN COALESCE(o.resolved_at, o.ts) END",
        "cancel_reason": "CASE WHEN o.status = 'cancelled' THEN CASE o.cancel_method WHEN 'voice' THEN 'user_ok_voice' "
                         "WHEN 'button' THEN 'user_ok_button' END END",
        "resolved_at": "CASE o.status WHEN 'cancelled' THEN NULL WHEN 'resolved' THEN COALESCE(o.resolved_at, o.ts) "
                       "ELSE o.resolved_at END",
        "dispatched_at": "CASE WHEN o.status IN ('notified', 'resolved') THEN COALESCE(o.caregiver_notified_at, o.ts) END"},
}


def _upgrade_v2(conn, schema: str) -> None:
    """Rebuild every table as v3 (STRICT, uuid, ...) and copy the rows, all in one transaction."""
    conn.commit()
    conn.execute("PRAGMA foreign_keys = OFF")          # only takes effect outside a transaction
    try:
        conn.execute("BEGIN IMMEDIATE")
        old = [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type = 'table'")
               if r[0] in TABLES]
        for kind, name in conn.execute("SELECT type, name FROM sqlite_master WHERE type IN ('index', 'trigger') "
                                       "AND sql IS NOT NULL").fetchall():
            conn.execute(f"DROP {kind.upper()} {name}")     # the v3 schema makes them again
        for t in old:
            conn.execute(f"ALTER TABLE {t} RENAME TO {t}__v2")
        for stmt in _statements(schema):
            conn.execute(stmt)
        for t in TABLES:
            if t not in old:
                continue
            new_cols = _columns(conn, t)
            old_cols = set(_columns(conn, f"{t}__v2"))
            fill = _V2_FILL.get(t, {})
            cols = [c for c in new_cols if c in fill or (c in old_cols and c not in ("uuid", "synced_at", "row_version"))]
            exprs = [fill.get(c, f"o.{c}") for c in cols]
            conn.execute(f"INSERT INTO {t} ({', '.join(cols)}) SELECT {', '.join(exprs)} FROM {t}__v2 AS o")
        for t in reversed(old):
            conn.execute(f"DROP TABLE {t}__v2")
        problems = conn.execute("PRAGMA foreign_key_check").fetchall()
        if problems:
            raise RuntimeError(f"upgrade stopped: {len(problems)} rows point to rows that do not exist "
                               f"(first: {tuple(problems[0])}); nothing was changed")
        conn.execute(f"PRAGMA user_version = {DB_VERSION}")
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.execute("PRAGMA foreign_keys = ON")


# --------------------------------------------------------------------------
# Sessions
# --------------------------------------------------------------------------
def start_session(conn, user_id: int, git_commit=None, start_battery_pct=None,
                  started_at=None, monotonic_start_ns=None, kind: str = "live", model_id=None,
                  clock_source=None, keep: bool = False, contract_version=None) -> int:
    """
    Insert a new session row and return its session_id.
    started_at / monotonic_start_ns default to "now"; a replay passes the
    first message's t_mono_ns so its timestamps convert consistently.
    kind: live / replay / walk_test / boot_check.  keep=True: never cleaned up.
    """
    if monotonic_start_ns is None:
        monotonic_start_ns = time.monotonic_ns()
    if contract_version is None:
        from contracts import SCHEMA_VERSION as contract_version
    cur = conn.execute(
        """INSERT INTO sessions (user_id, started_at, monotonic_start_s, git_commit, start_battery_pct,
                                 kind, contract_version, model_id, clock_source, keep)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
        (user_id, started_at or utc_now(), monotonic_start_ns / 1e9, git_commit, start_battery_pct,
         kind, contract_version, model_id, clock_source, int(bool(keep))))
    conn.commit()
    return cur.lastrowid


def end_session(conn, session_id: int, end_battery_pct=None, distance_walked_m=None,
                ended_at=None) -> None:
    conn.execute(
        """UPDATE sessions SET ended_at = ?, end_battery_pct = ?, distance_walked_m = ?
           WHERE session_id = ?""",
        (ended_at or utc_now(), end_battery_pct, distance_walked_m, session_id))
    conn.commit()


def session_clock(conn, session_id: int):
    """(started_at, monotonic_start_s) of a session, for mono_to_utc()."""
    row = conn.execute(
        "SELECT started_at, monotonic_start_s FROM sessions WHERE session_id = ?",
        (session_id,)).fetchone()
    if row is None:
        raise ValueError(f"session {session_id} does not exist")
    return row["started_at"], row["monotonic_start_s"]


if __name__ == "__main__":
    # Quick manual check:  python -m datalogger.db
    db_path = Path("data") / "visionpath.db"
    conn = open_db(db_path)
    tables = [r["name"] for r in conn.execute(
        "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")]
    conn.close()
    print(f"Database ready at {db_path.resolve()}")
    print(f"{len(tables)} tables: {', '.join(tables)}")
