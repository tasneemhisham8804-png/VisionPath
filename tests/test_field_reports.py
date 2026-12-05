"""Weeks 11 and 12: intervals, the telemetry check, the wellbeing field report and the final report.
Run with: python -m unittest discover -s tests -v"""
import contextlib
import csv
import io
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from datalogger.db import open_db, start_session, to_utc_text
from qa import anomalies, final_report as fr, stats, wellbeing_field as wf
from qa.walk_report import InputError


class Intervals(unittest.TestCase):
    def test_wilson_matches_the_textbook(self):
        p, lo, hi = stats.wilson(9, 10)
        self.assertAlmostEqual(lo, 0.5958, places=4)
        self.assertAlmostEqual(hi, 0.9821, places=4)
        self.assertEqual(stats.wilson(0, 0), (None, None, None))
        self.assertAlmostEqual(stats.wilson(10, 10)[2], 1.0)

    def test_exact_poisson(self):
        for k, lo, hi in [(0, 0.0, 3.6889), (1, 0.0253, 5.5716), (5, 1.6235, 11.6683), (20, 12.2165, 30.8884)]:
            got = stats.poisson(k)
            self.assertAlmostEqual(got[0], lo, places=3)
            self.assertAlmostEqual(got[1], hi, places=3)

    def test_rate_scales_to_the_unit(self):
        v, lo, hi = stats.rate(3, 40, 10)               # 3 false alerts in 40 min, per 10 min
        self.assertAlmostEqual(v, 0.75)
        self.assertLess(lo, v)
        self.assertGreater(hi, v)
        self.assertEqual(stats.rate(1, 0), (None, None, None))


class Telemetry(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.folder = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def scan(self, db, recordings=None):
        import sqlite3
        conn = sqlite3.connect(db)
        conn.row_factory = sqlite3.Row
        try:
            return anomalies.scan(conn, None, 300.0, recordings)
        finally:
            conn.close()

    def test_the_demo_problems_are_all_found(self):
        db = anomalies.demo_db(self.folder)
        findings, summary = self.scan(db, self.folder / "bb")
        what = {(f.level, f.what) for f in findings}
        for expected in [("high", "Slow stage"), ("high", "Camera or detector went quiet"), ("high", "Pi throttled"),
                         ("high", "Pi too hot"), ("high", "Session never ended"), ("high", "Camera went quiet")]:
            self.assertIn(expected, what)
        self.assertEqual([s["session"] for s in summary], [1, 2])

    def test_a_clean_replay_has_nothing_high(self):
        from datalogger.config import datalogger_settings, load_config
        from datalogger.run import Service
        from qa import faults
        s = dict(datalogger_settings(load_config()), db_path=self.folder / "c.db", blackbox_dir=self.folder / "bb")
        service = Service(s, source_kind="replay", monotonic_start_ns=faults.START_NS)
        for line in faults.stub():
            service.handle(line)
        service.close()
        findings, _ = self.scan(s["db_path"], self.folder / "bb")
        self.assertEqual([f for f in findings if f.level == "high"], [])

    def test_a_boot_check_session_is_not_a_crash(self):
        from bootcheck.check import FAIL, Result, record_faults
        from datalogger.db import end_session, utc_now
        conn = open_db(self.folder / "b.db")
        sid = start_session(conn, user_id=1)
        record_faults(conn, sid, [Result("IMU", FAIL, "no answer")], utc_now())
        end_session(conn, sid)
        conn.close()
        findings, _ = self.scan(self.folder / "b.db")
        self.assertEqual([f.what for f in findings], ["Boot check failed"])

    def test_status_rules(self):
        t0 = datetime(2026, 12, 7, 8, tzinfo=timezone.utc)
        base = {"session_id": 1, "throttled": 0, "cpu_temp_c": 50.0, "camera_ok": 1, "ultrasonic_ok": 1,
                "detector_ok": 1, "boot_check": "PASS", "disk_free_mb": 9000.0, "battery_pct": None, "internet": 1}
        rows = [dict(base, ts=to_utc_text(t0 + timedelta(minutes=20 * i)), internet=0, battery_pct=90 - 12 * i,
                     reason="every")
                for i in range(4)]
        rows[2]["disk_free_mb"] = 300.0
        found = {f.what for f in anomalies.check_status(rows)}
        self.assertEqual(found, {"No internet", "Disk almost full", "Battery dropping fast"})

    def test_modules_stopped_at_the_end_are_normal(self):
        t0 = to_utc_text(datetime(2026, 12, 7, 8, tzinfo=timezone.utc))
        row = {"session_id": 1, "ts": t0, "throttled": 0, "cpu_temp_c": 50.0, "camera_ok": 0, "ultrasonic_ok": 0,
               "detector_ok": 0, "boot_check": "PASS", "disk_free_mb": 9000.0, "battery_pct": None, "internet": 1}
        self.assertEqual(anomalies.check_status([dict(row, reason="end")]), [])
        found = {f.what for f in anomalies.check_status([dict(row, reason="every")])}
        self.assertEqual(found, {"Camera stopped", "Ultrasonic stopped", "Detector stopped"})

    def test_the_demo_is_the_same_on_every_computer(self):
        import time
        from unittest import mock
        counts = []
        for uptime_s in (25, 10 * 24 * 3600):          # a fresh machine, and a laptop on for 10 days
            with tempfile.TemporaryDirectory() as tmp, \
                    mock.patch.object(time, "monotonic_ns", lambda u=uptime_s: int(u * 1e9)):
                findings, _ = self.scan(anomalies.demo_db(Path(tmp)), Path(tmp) / "bb")
            counts.append(sorted(f.what for f in findings))
        self.assertEqual(counts[0], counts[1])

    def test_command_writes_the_report(self):
        db = anomalies.demo_db(self.folder)
        with contextlib.redirect_stdout(io.StringIO()) as out:
            code = anomalies.main(["--db", str(db)])
        self.assertEqual(code, 1)                        # it has high findings
        self.assertIn("Session never ended", out.getvalue())
        self.assertTrue((self.folder / "anomalies.md").is_file())


class WellbeingField(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.folder = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def test_demo_numbers(self):
        db, sheet = wf.demo(self.folder)
        r = wf.report(sheet, db)
        self.assertAlmostEqual(r["hours"], 8.0)
        self.assertEqual((r["checks"], r["escalations"], r["real"], r["false"]), (12, 3, 1, 2))
        self.assertAlmostEqual(r["rate8"][0], 2.0)
        self.assertEqual(sorted(round(s) for s in r["phone"]), [12, 18, 41])
        self.assertEqual(r["silent"], 0)

    def test_the_sheet_keeps_what_was_typed(self):
        db, sheet = wf.demo(self.folder)
        before = (sheet / wf.SHEET).read_text(encoding="utf-8-sig")
        conn = wf.open_ro(db)
        try:
            path, n, new = wf.write_sheet(sheet, wf.checks(conn))
        finally:
            conn.close()
        self.assertEqual((n, new), (3, 0))
        self.assertEqual(path.read_text(encoding="utf-8-sig"), before)

    def test_times(self):
        told = datetime(2026, 12, 7, 23, 59, 50, tzinfo=wf.TZ)
        self.assertEqual(wf.parse_time("00:00:10", told, "x"), told + timedelta(seconds=20))   # after midnight
        self.assertEqual(wf.parse_time("23:59:55", told, "x"), told + timedelta(seconds=5))
        self.assertIsNone(wf.parse_time("", told, "x"))
        with self.assertRaises(InputError):
            wf.parse_time("soon", told, "x")
        self.assertEqual(wf.one_of("غلط", wf.TRUTH_WORDS, "x"), wf.FALSE)

    def test_unmarked_escalations_are_not_counted_as_fine(self):
        conn = wf.open_ro(wf.demo(self.folder)[0])
        try:
            r = wf.analyse(conn, {})
        finally:
            conn.close()
        self.assertEqual(r["unmarked"], 3)
        self.assertIn("mark the 3", wf.verdict(r))
        self.assertTrue(any("not counted yet" in l for l in wf.lines(r)))

    def test_a_silent_failure_counts(self):
        db, sheet = wf.demo(self.folder)
        path = sheet / wf.SHEET
        with path.open(encoding="utf-8-sig", newline="") as f:
            rows = list(csv.DictReader(f))
        rows[0].update(arrived="no", notified_at="", acknowledged_at="")
        with path.open("w", encoding="utf-8-sig", newline="") as f:
            w = csv.DictWriter(f, fieldnames=wf.COLUMNS)
            w.writeheader()
            w.writerows(rows)
        r = wf.report(sheet, db)
        self.assertEqual(r["silent"], 1)
        self.assertEqual(len(r["phone"]), 2)


class FinalReport(unittest.TestCase):
    def test_every_kind_of_requirement(self):
        req = {r.id: r for r in fr.REQUIREMENTS}
        self.assertEqual(fr.judge(req["R1"], {"value": "212"}).status, fr.MET)
        self.assertEqual(fr.judge(req["R1"], {"value": "310"}).status, fr.NOT_MET)
        self.assertEqual(fr.judge(req["R1"], {"value": "280", "ci_low": "250", "ci_high": "320"}).status,
                         fr.MET_UNSURE)
        self.assertEqual(fr.judge(req["R2"], {"successes": "96", "trials": "100"}).status, fr.MET)
        self.assertEqual(fr.judge(req["R2"], {"successes": "19", "trials": "20"}).status, fr.MET_UNSURE)
        self.assertEqual(fr.judge(req["R3"], {"successes": "26", "trials": "30"}).status, fr.NOT_MET)
        self.assertEqual(fr.judge(req["R4"], {"events": "13", "hours": "1"}).status, fr.NOT_MET)   # 2.17 per 10 min
        self.assertEqual(fr.judge(req["R4"], {"events": "6", "hours": "1"}).status, fr.MET_UNSURE)  # 1, CI up to 2.2
        self.assertEqual(fr.judge(req["R7b"], {"events": "0", "trials": "40"}).status, fr.MET_UNSURE)
        self.assertEqual(fr.judge(req["R9"], {"events": "1", "hours": "2"}).status, fr.NOT_MET)
        self.assertEqual(fr.judge(req["R12b"], {"successes": "9", "trials": "10"}).status, fr.NOT_MET)
        self.assertEqual(fr.judge(req["R16"], {"passed": "نعم"}).status, fr.MET)
        self.assertEqual(fr.judge(req["R16"], {}).status, fr.NO_DATA)
        with self.assertRaises(InputError):
            fr.judge(req["R2"], {"successes": "many", "trials": "10"})

    def test_walk_results_fill_r2_and_r4(self):
        from qa import progress
        r1, r2, r4, rnd = fr.from_walks(progress.demo_rows())
        self.assertEqual(rnd, "Round 3 (W10)")
        self.assertEqual((r2["successes"], r2["trials"]), ("52", "55"))
        self.assertEqual(r4["events"], "5")
        self.assertEqual(fr.from_walks([]), ({}, {}, {}, None))

    def test_the_demo_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            rep = fr.demo(Path(tmp))
            md = fr.to_markdown(rep)
        status = {r.req.id: r.status for r in rep["rows"]}
        self.assertEqual(status["R14"], fr.NOT_MET)
        self.assertEqual(status["R10"], fr.NO_DATA)
        self.assertIn(status["R13"], (fr.MET, fr.MET_UNSURE))
        self.assertIn("## Ablations", md)
        self.assertIn("the full system is better", md)
        self.assertEqual(len(rep["rows"]), 20)

    def test_templates_are_never_overwritten(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            self.assertEqual(len(fr.write_templates(folder)), 2)
            (folder / fr.RESULTS).write_text("id,value\nR1,5\n", encoding="utf-8")
            self.assertEqual(fr.write_templates(folder), [])
            self.assertEqual((folder / fr.RESULTS).read_text(encoding="utf-8"), "id,value\nR1,5\n")


if __name__ == "__main__":
    unittest.main()
