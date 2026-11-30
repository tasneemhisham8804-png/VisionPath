"""Fall black box: 10 s before and 10 s after a fall. Run with: python -m unittest discover -s tests -v"""
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

from datalogger.blackbox import BlackBox, snapshot_types
from datalogger.config import datalogger_settings, load_config
from datalogger.run import Service
from datalogger.stub_stream import stub_stream
from qa import e2e

T0 = 1_000_000_000_000
S = 1_000_000_000


def imu(t_s):
    """A stand-in IMU message (the real format comes with the new message formats)."""
    return json.dumps({"msg_type": "imu_sample", "t_mono_ns": T0 + int(t_s * S), "ax": 0.0, "ay": 0.0, "az": 9.8})


def fall(t_s):
    return json.dumps({"msg_type": "fall_detected", "t_mono_ns": T0 + int(t_s * S), "source": "fall"})


def walk(seconds=60, falls=(), capture="replay"):
    """The stub stream plus IMU messages at 20 per second and falls at the given seconds, in time order."""
    lines = [(json.loads(l)["t_mono_ns"], l.replace('"capture":"replay"', f'"capture":"{capture}"'))
             for l in stub_stream(duration_s=seconds, fps=10)]
    lines += [(T0 + int(i / 20 * S), imu(i / 20)) for i in range(seconds * 20)]
    lines += [(T0 + int(f * S), fall(f)) for f in falls]
    return [l for _, l in sorted(lines, key=lambda x: x[0])]


def times(path):
    return [json.loads(l)["t_mono_ns"] for l in Path(path).read_text().splitlines() if l.strip()]


class FallFile(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def feed(self, box, lines, until_s=None):
        written = []
        for line in lines:
            if until_s is not None and json.loads(line)["t_mono_ns"] > T0 + until_s * S:
                break
            p = box.add(line)
            if p is not None:
                written.append(p)
        return written

    def test_written_only_once_the_10_seconds_after_have_arrived(self):
        box = BlackBox(self.dir)
        lines = walk(falls=[30])
        self.assertEqual([p for p in self.feed(box, lines, until_s=39.9) if p.name.endswith("_fall.jsonl")], [])
        self.assertEqual(box.pending_falls, 1)
        box2 = BlackBox(self.dir / "b")
        falls = [p for p in self.feed(box2, lines) if p.name.endswith("_fall.jsonl")]
        self.assertEqual(len(falls), 1)
        t = times(falls[0])
        self.assertGreaterEqual(min(t), T0 + 20 * S)                  # 10 s before the fall
        self.assertLessEqual(max(t), T0 + 40 * S)                     # 10 s after it
        self.assertGreater(max(t) - min(t), 19.9 * S)
        kinds = snapshot_types(falls[0])
        self.assertEqual(kinds["fall_detected"], 1)
        self.assertGreater(kinds["imu_sample"], 390)                  # IMU from before and after the fall
        self.assertGreater(kinds["camera_frame"], 190)

    def test_a_second_fall_within_10_s_is_the_same_file(self):
        box = BlackBox(self.dir)
        falls = [p for p in self.feed(box, walk(falls=[20, 25, 40])) if p.name.endswith("_fall.jsonl")]
        self.assertEqual(len(falls), 2)                               # 20 and 40; 25 is inside the first

    def test_the_buffer_keeps_enough_even_with_a_short_window(self):
        box = BlackBox(self.dir, window_s=5)
        falls = [p for p in self.feed(box, walk(falls=[30])) if p.name.endswith("_fall.jsonl")]
        self.assertGreater(max(times(falls[0])) - min(times(falls[0])), 19.9 * S)

    def test_other_triggers_still_work(self):
        box = BlackBox(self.dir)
        written = self.feed(box, walk(falls=[20]))
        self.assertTrue(any(p.name.endswith("_near_miss.jsonl") for p in written))


class InTheDatalogger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.settings = datalogger_settings(load_config())
        self.settings.update(db_path=self.dir / "v.db", blackbox_dir=self.dir / "blackbox")

    def tearDown(self):
        self.tmp.cleanup()

    def run_session(self, lines, settings=None):
        service = Service(settings or self.settings, source_kind="live", monotonic_start_ns=T0)
        for line in lines:
            service.handle(line)
        service.close()
        conn = sqlite3.connect(self.settings["db_path"])
        rows = conn.execute("SELECT trigger_type, duration_s, file_path FROM blackbox_snapshots "
                            "WHERE trigger_type = 'fall'").fetchall()
        conn.close()
        return rows

    def test_the_row_says_fall_and_20_seconds(self):
        rows = self.run_session(walk(falls=[30]))
        self.assertEqual([(r[0], r[1]) for r in rows], [("fall", 20)])
        self.assertTrue(Path(rows[0][2]).is_file())

    def test_a_fall_near_the_end_is_saved_when_the_session_closes(self):
        rows = self.run_session(walk(falls=[55]))                     # only 5 s after it before the stream ends
        self.assertEqual(len(rows), 1)
        t = times(rows[0][2])
        self.assertGreaterEqual(min(t), T0 + 45 * S)

    def test_the_seconds_come_from_the_config(self):
        settings = dict(self.settings, fall_before_s=3, fall_after_s=2)
        rows = self.run_session(walk(falls=[30]), settings)
        t = times(rows[0][2])
        self.assertGreaterEqual(min(t), T0 + 27 * S)
        self.assertLessEqual(max(t), T0 + 32 * S)

    def test_the_real_session_check_reads_fall_files(self):
        self.run_session(walk(falls=[30], capture="oakd"))
        steps = e2e.run_db(self.settings["db_path"], None, load_config())
        self.assertTrue(steps.passed, steps.rows)


if __name__ == "__main__":
    unittest.main()
