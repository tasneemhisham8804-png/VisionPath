"""Boot health check, with made-up devices. Run with: python -m unittest discover -s tests -v"""
import contextlib
import io
import json
import tempfile
import types
import unittest
from pathlib import Path

from bootcheck import check as bc
from bootcheck.__main__ import main
from datalogger.config import load_config
from datalogger.db import open_db, start_session

GGA_FIX = "$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47"
GGA_NOFIX = "$GPGGA,120000.00,,,,,0,00,99.99,,,,,,*66"


def ticking():
    t = iter(range(100_000))
    return lambda: next(t) * 0.5


def fake_serial(lines=(), error=None):
    class Port:
        def __init__(self, port, baud, timeout=None):
            if error:
                raise error
            self.lines = [l.encode() + b"\r\n" for l in lines]

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            return False

        def readline(self):
            return self.lines.pop(0) if self.lines else b""
    return types.SimpleNamespace(Serial=Port)


def fake_smbus(value=0x68, error=None):
    class Bus:
        def __init__(self, n):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            return False

        def read_byte_data(self, addr, reg):
            if error:
                raise error
            return value
    return types.SimpleNamespace(SMBus=Bus)


def fake_dai(devices=(), error=None):
    def find():
        if error:
            raise error
        return list(devices)
    return types.SimpleNamespace(Device=types.SimpleNamespace(getAllAvailableDevices=find))


S = dict(bc.DEFAULTS, gps_port="COM5", esp32_port="COM6", timeout_s=2)


class Devices(unittest.TestCase):
    def test_camera(self):
        self.assertEqual(bc.check_camera(S, fake_dai(["oak"])).status, bc.OK)
        self.assertEqual(bc.check_camera(S, fake_dai([])).status, bc.FAIL)
        self.assertEqual(bc.check_camera(S, fake_dai(error=RuntimeError("usb"))).status, bc.FAIL)
        self.assertEqual(bc.check_camera(dict(S, camera=""), fake_dai()).status, bc.NOT_SET)

    def test_ai_hat(self):
        self.assertEqual(bc.check_hailo(S, exists=lambda p: True).status, bc.OK)
        self.assertEqual(bc.check_hailo(S, exists=lambda p: False).status, bc.FAIL)

    def test_imu(self):
        self.assertEqual(bc.check_imu(S, fake_smbus()).status, bc.OK)
        wrong = bc.check_imu(S, fake_smbus(value=0x71))
        self.assertEqual(wrong.status, bc.FAIL)
        self.assertIn("0x71", wrong.detail)
        self.assertEqual(bc.check_imu(S, fake_smbus(error=OSError("Remote I/O error"))).status, bc.FAIL)

    def test_gps(self):
        ok = bc.check_gps(S, fake_serial(["$GPRMC,1", GGA_FIX]), ticking())
        self.assertEqual((ok.status, "has a fix" in ok.detail), (bc.OK, True))
        indoors = bc.check_gps(S, fake_serial([GGA_NOFIX]), ticking())
        self.assertEqual((indoors.status, "no fix" in indoors.detail), (bc.OK, True))     # no fix is not a failure
        self.assertEqual(bc.check_gps(S, fake_serial(["noise"]), ticking()).status, bc.FAIL)
        self.assertEqual(bc.check_gps(S, fake_serial(error=OSError("busy")), ticking()).status, bc.FAIL)
        self.assertEqual(bc.check_gps(dict(S, gps_port=""), fake_serial(), ticking()).status, bc.NOT_SET)

    def test_gps_fix_reading(self):
        self.assertTrue(bc.gps_fix([GGA_FIX]))
        self.assertFalse(bc.gps_fix([GGA_NOFIX]))
        self.assertIsNone(bc.gps_fix(["$GPRMC,1"]))

    def test_esp32(self):
        self.assertEqual(bc.check_esp32(S, fake_serial(["HB"]), ticking()).status, bc.OK)
        self.assertEqual(bc.check_esp32(S, fake_serial([]), ticking()).status, bc.FAIL)
        only_hb = dict(S, esp32_heartbeat_text="HB")
        self.assertEqual(bc.check_esp32(only_hb, fake_serial(["boot log"]), ticking()).status, bc.FAIL)
        self.assertEqual(bc.check_esp32(dict(S, esp32_port=""), fake_serial(), ticking()).status, bc.NOT_SET)

    def test_waits_three_heartbeats(self):
        calls = []

        def clock():
            calls.append(1)
            return len(calls) * 0.5
        bc.check_esp32(dict(S, esp32_heartbeat_s=4), fake_serial([]), clock)
        self.assertGreaterEqual(len(calls) * 0.5, 12)                  # 3 x 4 s


class Result(unittest.TestCase):
    def test_verdict(self):
        r = lambda st: bc.Result("x", st, "")
        self.assertEqual(bc.verdict([r(bc.OK), r(bc.OK)]), "PASS")
        self.assertEqual(bc.verdict([r(bc.OK), r(bc.NOT_SET)]), "PASS (some devices not checked yet)")
        self.assertEqual(bc.verdict([r(bc.OK), r(bc.FAIL)]), "FAIL")

    def test_config_section(self):
        s = bc.settings(load_config())
        self.assertEqual((s["imu_address"], s["hailo_device"], s["gps_port"]), (0x68, "/dev/hailo0", ""))

    def test_failures_become_faults(self):
        with tempfile.TemporaryDirectory() as tmp:
            conn = open_db(Path(tmp) / "v.db")
            sid = start_session(conn, user_id=1)
            n = bc.record_faults(conn, sid, [bc.Result("IMU", bc.FAIL, "no answer"), bc.Result("GPS", bc.OK, "")],
                                 "2026-11-30T10:00:00.000Z")
            rows = conn.execute("SELECT module, fault_type, detected_by, message FROM faults").fetchall()
            conn.close()
        self.assertEqual(n, 1)
        self.assertEqual(tuple(rows[0]), ("imu", "self_test_failed", "self_test", "IMU: no answer"))

    def test_demo_command(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            code = main(["--demo"])
        self.assertEqual(code, 0)
        self.assertIn("RESULT: PASS", out.getvalue())

    def test_command_saves_the_result(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            out = Path(tmp) / "boot.json"
            main(["--out", str(out)])
            data = json.loads(out.read_text())
        self.assertEqual([d["device"] for d in data["devices"]], ["camera", "AI HAT+", "IMU", "GPS", "ESP32"])


if __name__ == "__main__":
    unittest.main()
