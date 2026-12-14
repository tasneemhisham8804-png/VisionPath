"""
Cleanup of the on-device database (v3): keeps the Pi's file small without losing anything
that has not reached the server.

Rules
  1. Rows already uploaded (synced_at set) and older than keep_days (14) are deleted:
     whole walks (sessions and everything in them), then status rows and wellbeing checks
     outside a walk. Rows not uploaded yet are never deleted.
  2. Rows that are never uploaded (performance_metrics, location_logs with for_upload = 0)
     are deleted with their walk, or after keep_days when they have no walk.
  3. Emergencies older than keep_days are deleted: the emergency API delivered them long ago.
  4. Sessions with keep = 1 (field tests) and the landmark memory (routes, place_memory)
     are never cleaned up.
  5. If the data is still bigger than max_bytes (2 GB), the oldest local-only rows go
     first, then the oldest uploaded walks, until it is under 90 % of max_bytes.
  The black box files of deleted snapshots are deleted too.

Usage:
    from datalogger.retention import cleanup
    report = cleanup(conn)                  # once a day, or after each upload
    python -m datalogger.retention --db /data/san/visionpath.db [--dry-run]
"""

from __future__ import annotations

import argparse
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

from datalogger.db import to_utc_text

KEEP_DAYS = 14
MAX_BYTES = 2 * 1024 ** 3
TARGET = 0.9                     # after a size cleanup, stop at 90 % of max_bytes
CHUNK = 5000                     # rows deleted per step of the size cleanup

# children of a session that are uploaded: a walk is only deleted when all of them are uploaded
_UPLOADED_CHILDREN = ("obstacles", "faults", "alerts", "wellbeing_checks", "blackbox_snapshots",
                      "landmark_matches", "device_status")


def used_bytes(conn) -> int:
    """Bytes the data takes in the file (free pages are reused, so the file stops growing)."""
    page = conn.execute("PRAGMA page_size").fetchone()[0]
    pages = conn.execute("PRAGMA page_count").fetchone()[0]
    free = conn.execute("PRAGMA freelist_count").fetchone()[0]
    return (pages - free) * page


def _fully_uploaded_sql(alias: str = "s") -> str:
    parts = [f"{alias}.synced_at IS NOT NULL", f"{alias}.keep = 0"]
    for t in _UPLOADED_CHILDREN:
        parts.append(f"NOT EXISTS (SELECT 1 FROM {t} AS c WHERE c.session_id = {alias}.session_id "
                     f"AND c.synced_at IS NULL)")
    parts.append(f"NOT EXISTS (SELECT 1 FROM location_logs AS c WHERE c.session_id = {alias}.session_id "
                 f"AND c.for_upload = 1 AND c.synced_at IS NULL)")
    return " AND ".join(parts)


def _delete_sessions(conn, ids: list[int], dry_run: bool, report: dict) -> None:
    if not ids:
        return
    marks = ",".join("?" * len(ids))
    files = [r[0] for r in conn.execute(
        f"SELECT file_path FROM blackbox_snapshots WHERE session_id IN ({marks}) AND file_path IS NOT NULL", ids)]
    report["sessions"] += len(ids)
    if dry_run:
        return
    conn.execute(f"DELETE FROM sessions WHERE session_id IN ({marks})", ids)   # the rest cascades
    for f in files:
        try:
            Path(f).unlink(missing_ok=True)
            report["blackbox_files"] += 1
        except OSError:
            pass


def cleanup(conn, now: datetime | None = None, keep_days: int = KEEP_DAYS, max_bytes: int = MAX_BYTES,
            dry_run: bool = False) -> dict:
    """Run the rules above. Returns how many rows of each kind were (or would be) deleted."""
    now = now or datetime.now(timezone.utc)
    cutoff = to_utc_text(now - timedelta(days=keep_days))
    report = {"sessions": 0, "device_status": 0, "wellbeing_checks": 0, "emergency_events": 0,
              "performance_metrics": 0, "location_logs": 0, "blackbox_files": 0,
              "bytes_before": used_bytes(conn), "bytes_after": None, "over_limit": False}

    # 1 + 2: whole walks, old and fully uploaded
    old = [r[0] for r in conn.execute(
        f"""SELECT s.session_id FROM sessions AS s
            WHERE COALESCE(s.ended_at, s.started_at) < ? AND {_fully_uploaded_sql()}
            ORDER BY s.started_at""", (cutoff,))]
    _delete_sessions(conn, old, dry_run, report)

    # rows outside a walk
    for table, ts, extra in (("device_status", "ts", "synced_at IS NOT NULL"),
                             ("wellbeing_checks", "started_at", "synced_at IS NOT NULL"),
                             ("performance_metrics", "ts", "1 = 1")):
        where = f"session_id IS NULL AND {ts} < ? AND {extra}"
        n = conn.execute(f"SELECT COUNT(*) FROM {table} WHERE {where}", (cutoff,)).fetchone()[0]
        report[table] += n
        if n and not dry_run:
            conn.execute(f"DELETE FROM {table} WHERE {where}", (cutoff,))

    # 3: emergencies (links from checks and snapshots become NULL)
    n = conn.execute("SELECT COUNT(*) FROM emergency_events WHERE ts < ?", (cutoff,)).fetchone()[0]
    report["emergency_events"] += n
    if n and not dry_run:
        conn.execute("DELETE FROM emergency_events WHERE ts < ?", (cutoff,))
    if not dry_run:
        conn.commit()

    # 5: size limit
    if not dry_run and used_bytes(conn) > max_bytes:
        _shrink(conn, int(max_bytes * TARGET), report)
    report["bytes_after"] = used_bytes(conn)
    report["over_limit"] = report["bytes_after"] > max_bytes
    return report


def _shrink(conn, target: int, report: dict) -> None:
    """Delete in this order until under target: local-only rows, then uploaded walks, oldest first."""
    not_kept = "(session_id IS NULL OR session_id NOT IN (SELECT session_id FROM sessions WHERE keep = 1))"
    steps = (
        ("performance_metrics", f"SELECT metric_id FROM performance_metrics WHERE {not_kept} "
                                f"ORDER BY ts LIMIT {CHUNK}", "metric_id"),
        ("location_logs", f"SELECT log_id FROM location_logs WHERE for_upload = 0 AND {not_kept} "
                          f"ORDER BY ts LIMIT {CHUNK}", "log_id"),
    )
    for table, pick, key in steps:
        while used_bytes(conn) > target:
            ids = [r[0] for r in conn.execute(pick)]
            if not ids:
                break
            conn.execute(f"DELETE FROM {table} WHERE {key} IN ({','.join('?' * len(ids))})", ids)
            conn.commit()
            report[table] += len(ids)
    while used_bytes(conn) > target:
        ids = [r[0] for r in conn.execute(
            f"""SELECT s.session_id FROM sessions AS s
                WHERE s.ended_at IS NOT NULL AND {_fully_uploaded_sql()}
                ORDER BY s.started_at LIMIT 5""")]
        if not ids:
            break                     # what is left is not uploaded yet, or kept: never deleted
        _delete_sessions(conn, ids, False, report)
        conn.commit()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Clean up the on-device database (2 weeks, 2 GB).")
    ap.add_argument("--db", required=True, help="path of the database file")
    ap.add_argument("--days", type=int, default=KEEP_DAYS)
    ap.add_argument("--max-gb", type=float, default=MAX_BYTES / 1024 ** 3)
    ap.add_argument("--dry-run", action="store_true", help="only count, delete nothing")
    args = ap.parse_args(argv)
    from datalogger.db import open_db
    conn = open_db(args.db)
    try:
        r = cleanup(conn, keep_days=args.days, max_bytes=int(args.max_gb * 1024 ** 3), dry_run=args.dry_run)
    finally:
        conn.close()
    word = "would delete" if args.dry_run else "deleted"
    print(f"Cleanup ({word}): {r['sessions']} walks, {r['device_status']} status rows, "
          f"{r['wellbeing_checks']} wellbeing checks, {r['emergency_events']} emergencies, "
          f"{r['performance_metrics']} metric rows, {r['location_logs']} location rows, "
          f"{r['blackbox_files']} black box files")
    print(f"Data size: {r['bytes_before'] / 1e6:.1f} MB -> {r['bytes_after'] / 1e6:.1f} MB"
          + ("   WARNING: still over the limit (the rest is not uploaded yet, or kept)" if r["over_limit"] else ""))
    return 1 if r["over_limit"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
