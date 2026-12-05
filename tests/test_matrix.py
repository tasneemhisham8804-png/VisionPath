"""QA matrix (Week 9) and the bus recorder. Run with: python -m unittest discover -s tests -v"""
import contextlib
import csv
import io
import json
import tempfile
import unittest
from pathlib import Path

from datalogger.stub_stream import stub_stream
from qa import matrix as mx
from qa import record

T0 = 1_000_000_000_000


def write_csv(path, header, rows):
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


class Result(unittest.TestCase):
    def row(self, laptop, device=None):
        return mx.Row("X1", "A", "t", laptop, device=device)

    def test_how_a_row_ends(self):
        self.assertEqual(self.row(mx.PASS).result, mx.LAPTOP)            # not on the device yet
        self.assertEqual(self.row(mx.PASS, mx.PASS).result, mx.PASS)
        self.assertEqual(self.row(mx.WAIT, mx.PASS).result, mx.PASS)     # the device test is the real one
        self.assertEqual(self.row(mx.PASS, mx.FAIL).result, mx.FAIL)
        self.assertEqual(self.row(mx.FAIL, mx.PASS).result, mx.FAIL)
        self.assertEqual(self.row(mx.WAIT).result, mx.WAIT)
        self.assertEqual(self.row(mx.SKIP).result, mx.WAIT)

    def test_device_words(self):
        for word in ("pass", "PASS", "ok", "نجح", " yes "):
            self.assertEqual(mx.device_result(word), mx.PASS, word)
        for word in ("fail", "Fail", "فشل", "no"):
            self.assertEqual(mx.device_result(word), mx.FAIL, word)
        self.assertIsNone(mx.device_result(""))
        with self.assertRaises(mx.InputError):
            mx.device_result("maybe")


class Parts(unittest.TestCase):
    def test_degraded_modes_and_robustness(self):
        rows = mx.degraded_rows() + mx.robustness_rows()
        self.assertEqual([r.id for r in rows][:9], [f"A{i}" for i in range(1, 10)])
        self.assertEqual(len(rows), 15)
        self.assertNotIn(mx.FAIL, [r.laptop for r in rows])
        a = {r.id: r for r in rows}
        self.assertEqual(a["A1"].laptop, mx.PASS)                       # camera down: detected
        self.assertEqual(a["A2"].laptop, mx.WAIT)                       # IMU lost: waits for the IMU message
        self.assertIn("Malak", a["A2"].waits_for)
        self.assertEqual(a["A6"].laptop, mx.PASS)                       # no internet: device status
        self.assertEqual(a["A9"].laptop, mx.PASS)                       # overheating: device status

    def test_wellbeing_cases(self):
        rows = mx.wellbeing_rows(None)
        self.assertEqual([r.id for r in rows], [f"D{i}" for i in range(1, 12)])
        self.assertTrue(all(r.laptop == mx.PASS for r in rows))


class HardScenes(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "C1_dark.jsonl").write_text("\n".join(stub_stream(duration_s=60, fps=10)) + "\n")

    def tearDown(self):
        self.tmp.cleanup()

    def scenes(self, rows):
        write_csv(self.dir / "labels.csv", mx.SCENE_COLUMNS, rows)
        return {r.id: r for r in mx.scene_rows(self.dir)}

    def test_no_recording_waits(self):
        r = self.scenes([])
        self.assertEqual(len(r), 6)
        self.assertTrue(all(x.laptop == mx.WAIT for x in r.values()))

    def test_alert_in_time_passes(self):
        r = self.scenes([["C1", "C1_dark.jsonl", "0:45", ""]])       # the stub alerts at 43.2 s
        self.assertEqual(r["C1"].laptop, mx.PASS, r["C1"].laptop_detail)
        self.assertIn("43.2", r["C1"].laptop_detail)

    def test_late_alert_fails(self):
        r = self.scenes([["c1", "C1_dark.jsonl", "40", ""]])
        self.assertEqual(r["C1"].laptop, mx.FAIL)
        self.assertIn("late", r["C1"].laptop_detail)

    def test_no_alert_fails(self):
        lines = [l for l in stub_stream(duration_s=60, fps=10) if json.loads(l)["msg_type"] != "risk_alert"]
        (self.dir / "C3_glass.jsonl").write_text("\n".join(lines) + "\n")
        r = self.scenes([["C3", "C3_glass.jsonl", "50", ""]])
        self.assertEqual((r["C3"].laptop, r["C3"].laptop_detail), (mx.FAIL, "C3_glass.jsonl: no alert in the recording"))

    def test_missing_file_or_time_waits(self):
        r = self.scenes([["C2", "nothere.jsonl", "10", ""], ["C1", "C1_dark.jsonl", "", ""]])
        self.assertEqual(r["C2"].laptop, mx.WAIT)
        self.assertEqual(r["C1"].laptop, mx.WAIT)
        self.assertIn("fill must_alert_by", r["C1"].laptop_detail)


class DeviceSheet(unittest.TestCase):
    def test_created_then_kept(self):
        rows = [mx.Row("A1", "A", "Camera down", mx.PASS), mx.Row("D1", "D", "Okay by voice", mx.PASS)]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "device_results.csv"
            self.assertEqual(mx.update_device_sheet(path, rows), 2)
            write_csv(path, mx.DEVICE_COLUMNS, [["A1", "Camera down", "نجح", "2026-12-10", "Yasmin", "unplugged"],
                                                ["D1", "Okay by voice", "", "", "", ""]])
            rows.append(mx.Row("B1", "B", "Crash", mx.PASS))
            self.assertEqual(mx.update_device_sheet(path, rows), 1)          # B1 added, A1 untouched
            sheet = mx.read_device_sheet(path)
            self.assertEqual(sheet["A1"]["result"], "نجح")
            self.assertEqual(list(sheet), ["A1", "D1", "B1"])
            warnings = []
            self.assertEqual(mx.apply_device(rows, sheet, warnings), 1)
        self.assertEqual((rows[0].device, rows[0].result, rows[0].device_notes), (mx.PASS, mx.PASS, "unplugged"))
        self.assertEqual(rows[1].result, mx.LAPTOP)

    def test_plain_csv_from_an_arabic_windows_and_semicolons(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "device_results.csv"
            path.write_bytes("id;test;result;date;tester;notes\nA1;Camera down;نجح;;;فصلنا الكاميرا\n".encode("cp1256"))
            sheet = mx.read_device_sheet(path)
        self.assertEqual((sheet["A1"]["result"], sheet["A1"]["notes"]), ("نجح", "فصلنا الكاميرا"))

    def test_a_wrong_word_is_a_warning(self):
        rows = [mx.Row("A1", "A", "Camera down", mx.PASS)]
        warnings = []
        mx.apply_device(rows, {"A1": {"result": "maybe"}}, warnings)
        self.assertEqual(len(warnings), 1)
        self.assertIsNone(rows[0].device)


class Command(unittest.TestCase):
    def test_the_matrix_command(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as out:
            scenes = Path(tmp) / "scenes"
            scenes.mkdir()
            code = mx.main(["--out", tmp, "--scenes", str(scenes)])
            md = (Path(tmp) / "matrix.md").read_text(encoding="utf-8")
            with open(Path(tmp) / "matrix.csv", newline="", encoding="utf-8-sig") as f:
                table = list(csv.DictReader(f))
            sheet = mx.read_device_sheet(Path(tmp) / "device_results.csv")
        self.assertEqual(code, 0, out.getvalue())
        self.assertIn("RESULT: PASS", out.getvalue())
        self.assertEqual(len(table), 32)
        self.assertEqual(len(sheet), 32)
        for part in ("## A.", "## B.", "## C.", "## D."):
            self.assertIn(part, md)

    def test_a_device_failure_fails_the_matrix(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as out:
            write_csv(Path(tmp) / "device_results.csv", mx.DEVICE_COLUMNS, [["D3", "", "fail", "", "", ""]])
            code = mx.main(["--out", tmp, "--scenes", tmp])
        self.assertEqual(code, 1)
        self.assertIn("RESULT: FAIL", out.getvalue())


class Recorder(unittest.TestCase):
    def test_writes_every_line_until_the_time_is_up(self):
        lines = list(stub_stream(duration_s=2, fps=10))

        class FakeSub:
            def __init__(self):
                self.left = list(lines) + [None] * 50

            def recv(self):
                return self.left.pop(0) if self.left else None

        tick = iter(range(100_000))
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "scene" / "C1.jsonl"
            n = record.record(FakeSub(), out, duration_s=30, clock=lambda: next(tick) * 0.1, say=lambda *_: None)
            written = out.read_text(encoding="utf-8").splitlines()
        self.assertEqual(n, len(lines))
        self.assertEqual(written, [l.strip() for l in lines])


if __name__ == "__main__":
    unittest.main()
