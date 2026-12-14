"""Database v3 on the Pi: versions, STRICT tables, uuid, upload bookkeeping, v2 upgrade, cleanup.
Run with: python -m unittest tests.test_database_v3 -v"""
import re
import sqlite3
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from datalogger.db import (DB_VERSION, SYNCED_TABLES, TABLES, db_version, open_db, start_session,
                           to_utc_text, utc_now)
from datalogger.retention import cleanup, used_bytes

FIXTURES = Path(__file__).resolve().parent / "fixtures"
UUID4 = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
NOW = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)


def ago(days: float) -> str:
    return to_utc_text(NOW - timedelta(days=days))


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = Path(self.tmp.name) / "v.db"

    def tearDown(self):
        self.tmp.cleanup()


class FreshDatabase(Base):
    def setUp(self):
        super().setUp()
        self.conn = open_db(self.path)

    def tearDown(self):
        self.conn.close()
        super().tearDown()

    def test_version_and_strict(self):
        self.assertEqual(db_version(self.conn), DB_VERSION)
        for t in TABLES:
            sql = self.conn.execute("SELECT sql FROM sqlite_master WHERE name = ?", (t,)).fetchone()[0]
            self.assertTrue(sql.rstrip().endswith("STRICT"), t)

    def test_strict_refuses_wrong_types(self):
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("INSERT INTO sessions (user_id, started_at) VALUES ('one', ?)", (ago(0),))

    def test_every_uploaded_row_gets_a_uuid(self):
        sid = start_session(self.conn, user_id=1)
        start_session(self.conn, user_id=1)
        self.conn.execute("INSERT INTO location_logs (session_id, ts) VALUES (?, ?)", (sid, ago(0)))
        uuids = [r[0] for r in self.conn.execute("SELECT uuid FROM sessions UNION ALL SELECT uuid FROM location_logs")]
        self.assertEqual(len(set(uuids)), 3)
        self.assertTrue(all(UUID4.fullmatch(u) for u in uuids))
        for t in SYNCED_TABLES:
            cols = {r[1] for r in self.conn.execute(f"PRAGMA table_info({t})")}
            self.assertTrue({"uuid", "synced_at", "row_version"} <= cols, t)

    def test_session_fields(self):
        sid = start_session(self.conn, user_id=1, kind="walk_test", keep=True)
        row = self.conn.execute("SELECT * FROM sessions WHERE session_id = ?", (sid,)).fetchone()
        from contracts import SCHEMA_VERSION
        self.assertEqual((row["kind"], row["keep"], row["contract_version"]), ("walk_test", 1, SCHEMA_VERSION))
        with self.assertRaises(sqlite3.IntegrityError):
            start_session(self.conn, user_id=1, kind="party")

    def test_a_change_after_upload_marks_the_row_again(self):
        sid = start_session(self.conn, user_id=1)
        version = self.conn.execute("SELECT row_version FROM sessions").fetchone()[0]
        # the sync marks it uploaded, only if row_version is still the one it sent
        self.conn.execute("UPDATE sessions SET synced_at = ? WHERE session_id = ? AND row_version = ?",
                          (ago(0), sid, version))
        self.assertIsNotNone(self.conn.execute("SELECT synced_at FROM sessions").fetchone()[0])
        self.conn.execute("UPDATE sessions SET ended_at = ? WHERE session_id = ?", (utc_now(), sid))
        row = self.conn.execute("SELECT synced_at, row_version FROM sessions").fetchone()
        self.assertIsNone(row["synced_at"])
        self.assertEqual(row["row_version"], version + 1)

    def test_change_during_upload_is_not_lost(self):
        sid = start_session(self.conn, user_id=1)
        sent_version = self.conn.execute("SELECT row_version FROM sessions").fetchone()[0]
        self.conn.execute("UPDATE sessions SET end_battery_pct = 50 WHERE session_id = ?", (sid,))   # while uploading
        n = self.conn.execute("UPDATE sessions SET synced_at = ? WHERE session_id = ? AND row_version = ?",
                              (ago(0), sid, sent_version)).rowcount
        self.assertEqual(n, 0)                            # not marked: it goes again next time

    def test_emergency_status_follows_dates(self):
        ins = "INSERT INTO emergency_events (event_uid, user_id, ts, trigger_type) VALUES (?, 1, ?, ?)"
        self.conn.execute(ins, ("fall-00000001", ago(0), "fall"))
        status = lambda: self.conn.execute("SELECT status FROM emergency_events").fetchone()[0]
        self.assertEqual(status(), "triggered")
        self.conn.execute("UPDATE emergency_events SET dispatched_at = ?", (ago(0),))
        self.assertEqual(status(), "dispatched")
        self.conn.execute("UPDATE emergency_events SET caregiver_notified_at = ?", (ago(0),))
        self.assertEqual(status(), "delivered")
        self.conn.execute("UPDATE emergency_events SET cancelled_at = ?, cancel_reason = 'user_ok_voice'", (ago(0),))
        self.assertEqual(status(), "cancelled")
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute("UPDATE emergency_events SET resolved_at = ?", (ago(0),))   # ends one way only
        with self.assertRaises(sqlite3.IntegrityError):
            self.conn.execute(ins, ("btn-00000002", ago(0), "ambulance_button"))           # old name

    def test_reopen_is_current(self):
        self.conn.close()
        self.conn = open_db(self.path)
        self.assertEqual(db_version(self.conn), DB_VERSION)

    def test_newer_file_is_refused(self):
        self.conn.execute("PRAGMA user_version = 99")
        self.conn.commit()
        self.conn.close()
        with self.assertRaises(RuntimeError):
            open_db(self.path)
        self.conn = sqlite3.connect(self.path)


class UpgradeFromV2(Base):
    def make_v2(self):
        c = sqlite3.connect(self.path)
        c.executescript((FIXTURES / "pi_schema_v2.sql").read_text(encoding="utf-8"))
        c.execute("INSERT INTO sessions (session_id, user_id, started_at, ended_at) VALUES (7, 1, ?, ?)",
                  (ago(1), ago(0.9)))
        c.execute("INSERT INTO obstacles (obstacle_id, session_id, track_id, class) VALUES (3, 7, 12, 'pole')")
        c.execute("INSERT INTO alerts (session_id, obstacle_id, ts, priority) VALUES (7, 3, ?, 1)", (ago(1),))
        c.execute("INSERT INTO location_logs (session_id, ts, lat, lon) VALUES (7, ?, 30.04, 31.23)", (ago(1),))
        c.execute("INSERT INTO emergency_events (event_id, user_id, session_id, ts, trigger_type, status, "
                  "cancel_method) VALUES (1, 1, 7, ?, 'fall', 'cancelled', 'voice')", (ago(1),))
        c.execute("INSERT INTO emergency_events (event_id, user_id, session_id, ts, trigger_type, status) "
                  "VALUES (2, 1, 7, ?, 'ambulance_button', 'notified')", (ago(1),))
        c.execute("INSERT INTO wellbeing_checks (user_id, session_id, started_at, emergency_event_id) "
                  "VALUES (1, 7, ?, 2)", (ago(1),))
        c.execute("INSERT INTO routes (route_id, user_id) VALUES (1, 1)")
        c.execute("INSERT INTO place_memory (place_id, route_id, place_type, position_source, rel_x_m, rel_y_m) "
                  "VALUES (4, 1, 'stairs', 'vio', 12.5, -3.0)")
        c.execute("INSERT INTO landmark_matches (session_id, place_id, ts, distance) VALUES (7, 4, ?, 0.2)", (ago(1),))
        c.execute("INSERT INTO device_status (session_id, ts, reason, uploaded_at) VALUES (7, ?, 'start', ?)",
                  (ago(1), ago(0.5)))
        c.commit()
        c.close()

    def test_upgrade_keeps_and_maps_the_data(self):
        self.make_v2()
        conn = open_db(self.path)
        try:
            self.assertEqual(db_version(conn), DB_VERSION)
            self.assertTrue(self.path.with_name("v.v2-backup.db").exists())
            q = lambda sql: [tuple(r) for r in conn.execute(sql)]
            self.assertEqual(q("SELECT session_id, kind, keep FROM sessions"), [(7, "live", 0)])
            self.assertEqual(q("SELECT obstacle_id, track_id FROM obstacles"), [(3, 12)])
            self.assertEqual(q("SELECT obstacle_id FROM alerts"), [(3,)])
            self.assertEqual(q("SELECT for_upload, valid FROM location_logs"), [(1, 1)])
            self.assertEqual(q("SELECT event_uid, trigger_type, call_choice, status, cancel_reason "
                               "FROM emergency_events ORDER BY event_id"),
                             [("legacy-1", "fall", None, "cancelled", "user_ok_voice"),
                              ("legacy-2", "button", "ambulance", "dispatched", None)])
            self.assertEqual(q("SELECT emergency_event_id FROM wellbeing_checks"), [(2,)])
            self.assertEqual(q("SELECT user_id, hazard, position_source, east_m, north_m FROM place_memory"),
                             [(1, "step", "dead_reckoning", 12.5, -3.0)])
            self.assertAlmostEqual(q("SELECT similarity FROM landmark_matches")[0][0], 0.8)
            self.assertEqual(q("SELECT synced_at IS NOT NULL FROM device_status"), [(1,)])
            self.assertEqual(q("SELECT COUNT(*) FROM sessions WHERE uuid IS NULL OR synced_at IS NOT NULL"), [(0,)])
            self.assertEqual(conn.execute("PRAGMA foreign_keys").fetchone()[0], 1)
            names = {r[0] for r in conn.execute("SELECT name FROM sqlite_master")}
            self.assertFalse(any(n.endswith("__v2") for n in names))
            self.assertIn("trg_sessions_dirty", names)
            self.assertIn("ix_obstacles_session", names)
        finally:
            conn.close()
        open_db(self.path).close()                        # second open: already v3, nothing to do

    def test_failed_upgrade_changes_nothing(self):
        self.make_v2()
        c = sqlite3.connect(self.path)
        c.execute("INSERT INTO sessions (user_id, started_at) VALUES ('not a number', ?)", (ago(0),))  # STRICT refuses it
        c.commit()
        c.close()
        with self.assertRaises(sqlite3.Error):
            open_db(self.path)
        c = sqlite3.connect(self.path)
        try:
            self.assertEqual(c.execute("PRAGMA user_version").fetchone()[0], 0)
            self.assertEqual(c.execute("SELECT COUNT(*) FROM sessions").fetchone()[0], 2)
            self.assertIn("cancel_method", {r[1] for r in c.execute("PRAGMA table_info(emergency_events)")})
        finally:
            c.close()


class Cleanup(Base):
    def setUp(self):
        super().setUp()
        self.conn = open_db(self.path)
        self.box = Path(self.tmp.name) / "box"
        self.box.mkdir()

    def tearDown(self):
        self.conn.close()
        super().tearDown()

    def walk(self, days_ago: float, uploaded: bool = True, keep: bool = False) -> int:
        sid = start_session(self.conn, user_id=1, started_at=ago(days_ago), keep=keep)
        self.conn.execute("UPDATE sessions SET ended_at = ? WHERE session_id = ?", (ago(days_ago - 0.01), sid))
        self.conn.execute("INSERT INTO obstacles (session_id, track_id) VALUES (?, 1)", (sid,))
        self.conn.execute("INSERT INTO performance_metrics (session_id, ts, value) VALUES (?, ?, 1)", (sid, ago(days_ago)))
        self.conn.execute("INSERT INTO location_logs (session_id, ts, for_upload) VALUES (?, ?, 1)", (sid, ago(days_ago)))
        self.conn.execute("INSERT INTO location_logs (session_id, ts, for_upload) VALUES (?, ?, 0)", (sid, ago(days_ago)))
        f = self.box / f"walk{sid}.jsonl"
        f.write_text("{}\n")
        self.conn.execute("INSERT INTO blackbox_snapshots (session_id, ts, file_path) VALUES (?, ?, ?)",
                          (sid, ago(days_ago), str(f)))
        if uploaded:
            for t in ("sessions", "obstacles", "location_logs", "blackbox_snapshots"):
                self.conn.execute(f"UPDATE {t} SET synced_at = ? WHERE session_id = ? AND synced_at IS NULL"
                                  if t != "sessions" else
                                  "UPDATE sessions SET synced_at = ? WHERE session_id = ?", (ago(0), sid))
        self.conn.commit()
        return sid

    def sessions(self):
        return sorted(r[0] for r in self.conn.execute("SELECT session_id FROM sessions"))

    def test_two_weeks_rule(self):
        old = self.walk(20)
        old_not_uploaded = self.walk(20, uploaded=False)
        old_kept = self.walk(20, keep=True)
        recent = self.walk(3)
        self.conn.execute("INSERT INTO routes (user_id) VALUES (1)")
        self.conn.execute("INSERT INTO emergency_events (event_uid, user_id, ts) VALUES ('old-emergency', 1, ?)", (ago(30),))
        self.conn.execute("INSERT INTO emergency_events (event_uid, user_id, ts) VALUES ('new-emergency', 1, ?)", (ago(1),))
        self.conn.commit()
        r = cleanup(self.conn, now=NOW)
        self.assertEqual(r["sessions"], 1)
        self.assertEqual(self.sessions(), sorted([old_not_uploaded, old_kept, recent]))
        self.assertFalse((self.box / f"walk{old}.jsonl").exists())
        self.assertTrue((self.box / f"walk{recent}.jsonl").exists())
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM obstacles WHERE session_id = ?", (old,)).fetchone()[0], 0)
        self.assertEqual([r[0] for r in self.conn.execute("SELECT event_uid FROM emergency_events")], ["new-emergency"])
        self.assertEqual(self.conn.execute("SELECT COUNT(*) FROM routes").fetchone()[0], 1)   # memory stays

    def test_a_walk_with_one_row_not_uploaded_stays(self):
        sid = self.walk(20)
        self.conn.execute("UPDATE obstacles SET distance_m = 1.0 WHERE session_id = ?", (sid,))   # changed: upload again
        self.conn.commit()
        cleanup(self.conn, now=NOW)
        self.assertEqual(self.sessions(), [sid])

    def test_dry_run_deletes_nothing(self):
        sid = self.walk(20)
        r = cleanup(self.conn, now=NOW, dry_run=True)
        self.assertEqual(r["sessions"], 1)
        self.assertEqual(self.sessions(), [sid])

    def test_size_limit_removes_local_rows_first(self):
        sid = self.walk(2)
        self.conn.executemany("INSERT INTO performance_metrics (session_id, ts, value, tags) VALUES (?, ?, 1, ?)",
                              [(sid, ago(2), '{"pad": "' + "x" * 400 + '"}')] * 3000)
        self.conn.commit()
        before = used_bytes(self.conn)
        r = cleanup(self.conn, now=NOW, max_bytes=before // 2)
        self.assertGreater(r["performance_metrics"], 0)
        self.assertEqual(self.sessions(), [sid])                 # local rows were enough: the walk stays
        self.assertFalse(r["over_limit"])

    def test_size_limit_never_deletes_rows_not_uploaded(self):
        unsent = self.walk(2, uploaded=False)
        uploaded = self.walk(3)
        kept = self.walk(4, keep=True)
        r = cleanup(self.conn, now=NOW, max_bytes=1)            # impossible limit
        self.assertEqual(self.sessions(), sorted([unsent, kept]))
        self.assertNotIn(uploaded, self.sessions())
        self.assertTrue(r["over_limit"])


if __name__ == "__main__":
    unittest.main()
