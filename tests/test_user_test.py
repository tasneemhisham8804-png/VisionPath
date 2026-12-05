"""User test R13 and the route rounds progress chart (Week 10). Run with: python -m unittest discover -s tests -v"""
import contextlib
import csv
import io
import math
import tempfile
import unittest
from pathlib import Path

from qa import progress as pr
from qa import user_test as ut
from qa.walk_report import InputError


def rows_of(path):
    with open(path, newline="", encoding="utf-8-sig") as f:
        return list(csv.DictReader(f))


def write(path, header, rows):
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


class Statistics(unittest.TestCase):
    def test_sus_score(self):
        self.assertEqual(ut.sus_score([3] * 10), 50.0)
        self.assertEqual(ut.sus_score([5, 1] * 5), 100.0)                 # best answers
        self.assertEqual(ut.sus_score([1, 5] * 5), 0.0)                   # worst answers
        self.assertEqual(ut.sus_score([4, 2, 4, 2, 4, 2, 4, 2, 4, 1]), 77.5)
        with self.assertRaises(ValueError):
            ut.sus_score([3] * 9)
        with self.assertRaises(ValueError):
            ut.sus_score([6] + [3] * 9)

    def test_mean_and_interval(self):
        m, low, high = ut.mean_ci([2, 1, 2, 2, 3, 0, 3, 1])                # n = 8, df 7, t = 2.365
        self.assertAlmostEqual(m, 1.75)
        sd = math.sqrt(sum((v - 1.75) ** 2 for v in [2, 1, 2, 2, 3, 0, 3, 1]) / 7)
        self.assertAlmostEqual(high - m, 2.365 * sd / math.sqrt(8))
        self.assertEqual(ut.mean_ci([4])[1:], (None, None))              # one value: no interval
        self.assertEqual(ut.t95(35), ut.T95[30])                          # between rows: the safer one
        self.assertEqual(ut.t95(500), 1.96)

    def test_sign_test(self):
        self.assertEqual(ut.sign_test([1, 1, 1, 1, 1, 1, 0, 0])[:3], (6, 0, 2))
        self.assertAlmostEqual(ut.sign_test([1] * 6)[3], 2 / 64)            # exact: 2 x (1/2)^6
        self.assertEqual(ut.sign_test([1, -1])[3], 1.0)
        self.assertEqual(ut.sign_test([0, 0])[3], 1.0)

    def test_order_is_balanced(self):
        for n in (2, 7, 10, 13):
            order = ut.balanced_order(n, seed=1)
            self.assertLessEqual(abs(order.count(ut.CANE) - order.count(ut.DEVICE)), 1)
        self.assertEqual(ut.balanced_order(10, 5), ut.balanced_order(10, 5))          # same seed, same order


class Sheets(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name) / "ut"

    def tearDown(self):
        self.tmp.cleanup()

    def test_new_folder(self):
        paths = ut.new_folder(self.dir, 6, seed=3)
        self.assertEqual([p.name for p in paths], ["course.csv", "participants.csv", "trials.csv", "sus.csv"])
        people = rows_of(self.dir / "participants.csv")
        trials = rows_of(self.dir / "trials.csv")
        self.assertEqual(len(people), 6)
        self.assertEqual(len(trials), 12)
        for p in people:                                                  # walk 1 = the participant's first
            mine = [t for t in trials if t["participant"] == p["participant"]]
            self.assertEqual([t["condition"] for t in mine][0], p["first"])
            self.assertEqual({t["condition"] for t in mine}, {ut.CANE, ut.DEVICE})
        with self.assertRaises(InputError):
            ut.new_folder(self.dir, 6, seed=3)                            # never overwrites

    def fill(self, collisions, sus=None, course=True, trained="yes"):
        ut.new_folder(self.dir, len(collisions), seed=1)
        if course:
            (self.dir / "course.csv").write_text(ut.DEMO_COURSE, encoding="utf-8")
        people = rows_of(self.dir / "participants.csv")
        write(self.dir / "participants.csv", ut.PARTICIPANT_COLUMNS,
              [[p["participant"], p["first"], trained, "yes", ""] for p in people])
        trials = []
        for p in people:
            cane, device = collisions[p["participant"]]
            n = {ut.CANE: cane, ut.DEVICE: device}
            second = ut.DEVICE if p["first"] == ut.CANE else ut.CANE
            trials += [[p["participant"], 1, p["first"], n[p["first"]], 5, ""],
                       [p["participant"], 2, second, n[second], 5, ""]]
        write(self.dir / "trials.csv", ut.TRIAL_COLUMNS, trials)
        if sus is not None:
            write(self.dir / "sus.csv", ut.SUS_COLUMNS, [[p["participant"]] + a + [""] for p, a in zip(people, sus)])

    def test_clear_improvement_meets_r13(self):
        self.fill({"P01": (3, 1), "P02": (2, 1), "P03": (4, 2), "P04": (2, 1)}, sus=[[4, 2] * 5] * 4)
        r = ut.report(self.dir)
        self.assertTrue(r["met"])
        self.assertIs(r["collisions_met"], True)
        self.assertEqual(r["sus"], [75.0] * 4)
        self.assertEqual(r["sign"][:3], (4, 0, 0))
        self.assertTrue((self.dir / "collisions.svg").is_file())
        self.assertIn("R13 met", (self.dir / "report.md").read_text(encoding="utf-8"))

    def test_fewer_but_not_sure(self):
        self.fill({"P01": (3, 1), "P02": (1, 2), "P03": (2, 2), "P04": (2, 1)}, sus=[[4, 2] * 5] * 4)
        r = ut.report(self.dir)
        self.assertEqual(r["collisions_met"], "unsure")
        self.assertFalse(r["met"])

    def test_low_sus_is_not_met(self):
        self.fill({"P01": (3, 1), "P02": (2, 1), "P03": (4, 2)}, sus=[[3] * 10] * 3)
        r = ut.report(self.dir)
        self.assertIs(r["sus_met"], False)
        self.assertFalse(r["met"])

    def test_warnings(self):
        self.fill({"P01": (3, 1), "P02": (2, 1)}, course=False, trained="")
        r = ut.report(self.dir)
        text = " | ".join(r["warnings"])
        self.assertIn("course.csv is empty", text)
        self.assertIn("no cane familiarization", text)

    def test_unfinished_participant_is_left_out(self):
        self.fill({"P01": (3, 1), "P02": (2, 1), "P03": (2, 0)})
        trials = rows_of(self.dir / "trials.csv")
        for t in trials:
            if t["participant"] == "P03" and t["condition"] == ut.DEVICE:
                t["collisions"] = ""
        write(self.dir / "trials.csv", ut.TRIAL_COLUMNS, [[t[c] for c in ut.TRIAL_COLUMNS] for t in trials])
        r = ut.report(self.dir)
        self.assertEqual([p.id for p in r["done"]], ["P01", "P02"])
        self.assertTrue(any("P03: not finished" in w for w in r["warnings"]))

    def test_bad_values_stop_the_report(self):
        self.fill({"P01": (3, 1), "P02": (2, 1)})
        trials = rows_of(self.dir / "trials.csv")
        trials[0]["collisions"] = "two"
        write(self.dir / "trials.csv", ut.TRIAL_COLUMNS, [[t[c] for c in ut.TRIAL_COLUMNS] for t in trials])
        with self.assertRaises(InputError):
            ut.report(self.dir)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(ut.main([str(self.dir)]), 2)

    def test_arabic_words(self):
        self.assertEqual(ut.word("عصاية", (ut.CANE, ut.DEVICE), "x"), ut.CANE)
        self.assertEqual(ut.word("جهاز", (ut.CANE, ut.DEVICE), "x"), ut.DEVICE)
        self.assertEqual(ut.word("فوق", ("ground", "overhead"), "x"), "overhead")

    def test_demo_command(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            code = ut.main(["--demo"])
        self.assertEqual(code, 0)
        self.assertIn("RESULT: R13 MET", out.getvalue())


class Progress(unittest.TestCase):
    def test_series_and_files(self):
        data = pr.series(pr.demo_rows(), None)
        self.assertEqual(list(data), ["A", "B", "C", "All"])
        self.assertEqual(len(data["All"]["recall"]), 3)
        self.assertGreater(data["All"]["recall"][2], data["All"]["recall"][0])
        with tempfile.TemporaryDirectory() as tmp:
            pr.make(pr.demo_rows(), None, Path(tmp))
            svg = (Path(tmp) / "progress.svg").read_text(encoding="utf-8")
            md = (Path(tmp) / "progress.md").read_text(encoding="utf-8")
        self.assertIn("<polyline", svg)
        self.assertIn("All routes", md)

    def test_a_missing_round_leaves_a_gap(self):
        rows = [r for r in pr.demo_rows() if r["round"] != pr.ROUTE_ROUNDS[1]]
        data = pr.series(rows, None)
        self.assertIsNone(data["All"]["recall"][1])
        self.assertIsNotNone(data["All"]["recall"][2])

    def test_no_rounds_yet(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()) as out:
            empty = Path(tmp) / "walk_results.csv"
            code = pr.main(["--csv", str(empty), "--out", tmp])
            self.assertFalse((Path(tmp) / "progress.svg").exists())
        self.assertEqual(code, 1)
        self.assertIn("No route rounds yet", out.getvalue())


if __name__ == "__main__":
    unittest.main()
