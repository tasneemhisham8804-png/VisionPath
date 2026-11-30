"""Device status history on the Pi. Run with: python -m unittest discover -s tests -v"""
import contextlib
import io
import json
import socket
import sqlite3
import tempfile
import types
import unittest
from pathlib import Path

from datalogger import status as st
from datalogger.config import datalogger_settings, load_config
from datalogger.db import open_db, start_session
from datalogger.run import Service
from datalogger.stub_stream import stub_stream
from qa.health import Health

T0 = 1_000_000_000_000


def fixed(**values):
    """Readings that return fixed values."""
    return {k: (lambda v=v: v) for k, v in values.items()}


class Readings(unittest.TestCase):
    def test_throttled(self):
        self.assertEqual(st.parse_throttled("throttled=0x0"), 0)
        self.assertEqual(st.parse_throttled("throttled=0x50005\n"), 1)
        self.assertIsNone(st.parse_throttled("vcgencmd: not found"))
        ok = lambda *a, **k: types.SimpleNamespace(returncode=0, stdout="throttled=0x0\n")
        self.assertEqual(st.throttled(run=ok), 0)

        def missing(*a, **k):
            raise FileNotFoundError("vcgencmd")
        self.assertIsNone(st.throttled(run=missing))

    def test_cpu_temp_and_boot_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp) / "temp"
            t.write_text("48312\n")
            self.assertEqual(st.cpu_temp_c(str(t)), 48.3)
            self.assertIsNone(st.cpu_temp_c(str(Path(tmp) / "none")))
            b = Path(tmp) / "boot.json"
            b.write_text(json.dumps({"result": "PASS"}))
            self.assertEqual(st.boot_check(b), "PASS")
            self.assertIsNone(st.boot_check(Path(tmp) / "none.json"))

    def test_internet(self):
        self.assertIsNone(st.internet("", 443))                          # backend not set yet
        server = socket.socket()
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        port = server.getsockname()[1]
        try:
            self.assertEqual(st.internet("127.0.0.1", port, timeout_s=1), 1)
        finally:
            server.close()
        self.assertEqual(st.internet("127.0.0.1", port, timeout_s=1), 0)  # nothing listening now

    def test_module_states_from_the_health_watch(self):
        h = Health()
        self.assertEqual(st.module_states(h), {"camera_ok": None, "ultrasonic_ok": None, "detector_ok": None})
        for line in stub_stream(duration_s=2, fps=10):
            h.feed(line)
        self.assertEqual(st.module_states(h), {"camera_ok": 1, "ultrasonic_ok": 1, "detector_ok": 1})
        h.tick(T0 + 10_000_000_000)                                       # 8 s of silence
        self.assertEqual(st.module_states(h)["camera_ok"], 0)


class Recorder(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db = Path(self.tmp.name) / "v.db"
        self.conn = open_db(self.db)
        self.sid = start_session(self.conn, user_id=1)
        self.t = {"now": 0.0}

    def tearDown(self):
        self.conn.close()
        self.tmp.cleanup()

    def recorder(self, every_s=3600):
        return st.StatusRecorder(self.conn, self.sid, dict(st.settings(None), every_s=every_s), self.db,
                                 readings=fixed(internet=1, cpu_temp_c=51.2, throttled=0, boot_check="PASS"),
                                 clock=lambda: self.t["now"])

    def rows(self):
        return self.conn.execute("SELECT reason, internet, cpu_temp_c, boot_check, gps_fix FROM device_status "
                                 "ORDER BY status_id").fetchall()

    def test_once_an_hour(self):
        r = self.recorder()
        r.tick()                                                          # start
        for minutes in (10, 30, 59):
            self.t["now"] = minutes * 60
            self.assertIsNone(r.tick())
        self.t["now"] = 3600
        r.tick()                                                          # one hour later
        self.assertEqual([tuple(x)[0] for x in self.rows()], ["start", "every"])
        self.assertEqual(tuple(self.rows()[0])[1:], (1, 51.2, "PASS", None))   # GPS waits for its format

    def test_the_hour_comes_from_the_config(self):
        self.assertEqual(st.settings(load_config())["every_s"], 3600)
        r = self.recorder(every_s=600)
        r.tick()
        self.t["now"] = 600
        r.tick()
        self.assertEqual(len(self.rows()), 2)

    def test_show_and_now_command(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            st.main(["--now", "--db", str(self.db)])
        self.assertIn("now", out.getvalue())
        self.assertIn("free MB", out.getvalue())


class InTheDatalogger(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.settings = datalogger_settings(load_config())
        self.settings.update(db_path=Path(self.tmp.name) / "v.db", blackbox_dir=Path(self.tmp.name) / "bb")

    def tearDown(self):
        self.tmp.cleanup()

    def reasons(self, kind):
        service = Service(self.settings, source_kind=kind, monotonic_start_ns=T0)
        for line in stub_stream(duration_s=5, fps=10):
            service.handle(line)
        service.tick()
        service.close()
        conn = sqlite3.connect(self.settings["db_path"])
        rows = [r[0] for r in conn.execute("SELECT reason FROM device_status ORDER BY status_id")]
        conn.close()
        return rows

    def test_live_session_writes_start_and_end(self):
        self.assertEqual(self.reasons("live"), ["start", "end"])

    def test_replays_write_nothing(self):
        self.assertEqual(self.reasons("replay"), [])


if __name__ == "__main__":
    unittest.main()
