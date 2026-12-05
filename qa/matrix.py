"""
QA matrix (Week 9): every test in one table, and whether it passed.

    python -m qa.matrix          # run everything, print the matrix, save qa/matrix/matrix.md and matrix.csv

Four parts:
  A  the degraded modes table (TDR section 7), by fault injection (qa/faults.py)
  B  robustness of what exists today (qa/faults.py)
  C  hard scenes: darkness, glare, glass, plain or shiny surfaces, rain or fog, closer than 40 cm.
     Each one is a recording from the device in qa/hard_scenes/ (see the README there)
  D  the 11 wellbeing cases (wellbeing/cases.py)

Two result columns:
  Laptop  run here and now, on recordings (replay)
  Device  the same test on the real device, typed by hand in qa/matrix/device_results.csv
          (Excel opens it): pass or fail (نجح or فشل also work), the date, who tested, notes

The result of a row:
  PASS    passed on the device (and not failed on the laptop)
  FAIL    failed on the laptop or on the device
  LAPTOP  passed on the laptop, not tested on the device yet
  WAIT    nothing to run yet: matrix.md says what it waits for

Exit code: 0 nothing failed, 1 something failed.
"""

from __future__ import annotations

import argparse
import csv
import json
import sys
from dataclasses import dataclass
from datetime import date
from pathlib import Path

from datalogger.config import REPO_ROOT
from qa import faults
from qa.walk_report import InputError, read_text, seconds

MATRIX_DIR = REPO_ROOT / "qa" / "matrix"
SCENES_DIR = REPO_ROOT / "qa" / "hard_scenes"

PASS, FAIL, WAIT, SKIP, LAPTOP = "PASS", "FAIL", "WAIT", "SKIP", "LAPTOP"

PARTS = {
    "A": "Degraded modes (TDR section 7)",
    "B": "Robustness of what exists today",
    "C": "Hard scenes (recordings from the device)",
    "D": "Wellbeing check: the 11 cases",
}

# id, scene, what makes it hard, what must happen
HARD_SCENES = [
    ("C1", "Darkness (night street, dim corridor)", "the camera and the depth get weak",
     "alert before the walker reaches 2 m"),
    ("C2", "Glare (sun or headlights into the camera)", "the camera is blinded",
     "alert before the walker reaches 2 m"),
    ("C3", "Glass door or shop window", "the depth is wrong on glass",
     "alert before the walker reaches 2 m"),
    ("C4", "Plain wall or shiny floor", "the depth fails on surfaces without texture",
     "alert before the walker reaches 2 m"),
    ("C5", "Rain or fog", "lower confidence, so the alert should come a little earlier",
     "alert before the walker reaches 2 m"),
    ("C6", "Object closer than 40 cm", "no depth that close: ultrasonic only",
     "alert within 1 s of the object appearing"),
]
SCENE_COLUMNS = ["id", "file", "must_alert_by", "notes"]
SCENE_OWNERS = "a recording on the device (Talal with Yasmin; dark and glare with Malak Emad)"

DEVICE_COLUMNS = ["id", "test", "result", "date", "tester", "notes"]
PASS_WORDS = {"pass", "passed", "ok", "yes", "y", "p", "نجح", "ناجح", "نعم", "تمام", "اه"}
FAIL_WORDS = {"fail", "failed", "no", "n", "f", "x", "فشل", "فاشل", "لا"}
WELLBEING_DEVICE = "live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim)"


@dataclass
class Row:
    id: str
    part: str
    test: str
    laptop: str                     # PASS / FAIL / WAIT / SKIP
    laptop_detail: str = ""
    waits_for: str = ""
    must: str = ""
    device: str | None = None       # PASS / FAIL / None (not tested yet)
    device_date: str = ""
    device_tester: str = ""
    device_notes: str = ""

    @property
    def result(self) -> str:
        if FAIL in (self.laptop, self.device):
            return FAIL
        if self.device == PASS:
            return PASS
        if self.laptop == PASS:
            return LAPTOP
        return WAIT


# ---------------------------------------------------------------- A and B: fault injection

def _status(results) -> str:
    if any(ok is False for ok, _ in results):
        return FAIL
    if all(ok is None for ok, _ in results):
        return SKIP
    return PASS


def degraded_rows() -> list[Row]:
    rows = []
    for i, (failure, detected_by, behaviour, perceives, checks, waits_for) in enumerate(faults.DEGRADED_MODES, 1):
        test = f"{failure}: {detected_by} -> {behaviour}"
        must = f"{behaviour}. The user perceives: {perceives}"
        if not checks:
            rows.append(Row(f"A{i}", "A", test, WAIT, "", waits_for, must))
            continue
        results = [check() for check in checks]
        rows.append(Row(f"A{i}", "A", test, _status(results), "; ".join(d for _, d in results),
                        f"the system's behaviour: {waits_for}", must))
    return rows


def robustness_rows() -> list[Row]:
    rows = []
    for i, (name, check) in enumerate(faults.ROBUSTNESS, 1):
        ok, detail = check()
        rows.append(Row(f"B{i}", "B", name, SKIP if ok is None else (PASS if ok else FAIL), detail,
                        must="no crash, and the problem is noticed"))
    return rows


# ---------------------------------------------------------------- C: hard scenes

def _read_by_id(path: Path) -> dict[str, dict]:
    """The lines of a sheet by their id. Excel may save with commas or semicolons."""
    if not path.is_file():
        return {}
    text = read_text(path)
    first = text.splitlines()[0] if text.strip() else ""
    reader = csv.DictReader(text.splitlines(), delimiter=";" if first.count(";") > first.count(",") else ",")
    rows = [{(k or "").strip().lower(): (v or "").strip() for k, v in r.items() if k} for r in reader]
    return {r["id"].upper(): r for r in rows if r.get("id")}


def read_scene_labels(path: Path) -> dict[str, dict]:
    return _read_by_id(path)


def check_scene(recording: Path, must_alert_by_s: float | None) -> tuple[str, str]:
    """Replay the recording (no crash), then: did the first risk_alert come in time?"""
    lines = [line for line in recording.read_text(encoding="utf-8").splitlines() if line.strip()]
    if not lines:
        return FAIL, "the recording is empty"
    replayed = faults.replay(lines)
    if replayed.get("crashed"):
        return FAIL, f"the replay crashed: {replayed['crashed']}"
    start, alerts = None, []
    for line in lines:
        try:
            d = json.loads(line)
            t = int(d["t_mono_ns"])
        except (ValueError, KeyError, TypeError):
            continue
        start = t if start is None else min(start, t)
        if d.get("msg_type") == "risk_alert":
            alerts.append(t)
    if not alerts:
        return FAIL, "no alert in the recording"
    first = (min(alerts) - start) / 1e9
    if must_alert_by_s is None:
        return WAIT, f"first alert at {first:.1f} s; fill must_alert_by in labels.csv"
    if first <= must_alert_by_s:
        return PASS, f"alert at {first:.1f} s, needed by {must_alert_by_s:g} s"
    return FAIL, f"alert at {first:.1f} s: late, needed by {must_alert_by_s:g} s"


def scene_rows(scenes_dir: Path = SCENES_DIR) -> list[Row]:
    labels = read_scene_labels(scenes_dir / "labels.csv")
    rows = []
    for sid, name, why, must in HARD_SCENES:
        test, must = name, f"{must} (hard because {why})"
        lab = labels.get(sid, {})
        file = (lab.get("file") or "").strip()
        if not file:
            rows.append(Row(sid, "C", test, WAIT, "", SCENE_OWNERS, must))
            continue
        path = scenes_dir / file
        if not path.is_file():
            rows.append(Row(sid, "C", test, WAIT, f"{file} is not in {scenes_dir.name}/", "the recording file", must))
            continue
        try:
            by = seconds(lab.get("must_alert_by") or "")
        except InputError as e:
            rows.append(Row(sid, "C", test, WAIT, f"must_alert_by: {e}", "a time like 0:42 in labels.csv", must))
            continue
        status, detail = check_scene(path, by)
        rows.append(Row(sid, "C", test, status, f"{file}: {detail}",
                        "must_alert_by in labels.csv" if status == WAIT else "", must))
    return rows


# ---------------------------------------------------------------- D: wellbeing

def wellbeing_rows(cfg: dict | None) -> list[Row]:
    from wellbeing import cases as wc
    results = wc.run_all(cfg)
    results.pop()                                   # the database counts, not a case
    rows = []
    for r in results:
        c = r["case"]
        rows.append(Row(f"D{c.number}", "D", c.title, PASS if r["ok"] else FAIL,
                        f"got: {wc.describe(r['got'])}", WELLBEING_DEVICE, wc.describe(c.expect)))
    return rows


# ---------------------------------------------------------------- the device column (typed by hand)

def device_result(text: str) -> str | None:
    t = (text or "").strip().lower()
    if not t:
        return None
    if t in PASS_WORDS:
        return PASS
    if t in FAIL_WORDS:
        return FAIL
    raise InputError(f"result {text!r}: write pass or fail (نجح or فشل)")


def read_device_sheet(path: Path) -> dict[str, dict]:
    return _read_by_id(path)


def update_device_sheet(path: Path, rows: list[Row]) -> int:
    """Create the sheet, or add the rows it does not have yet. Never changes a filled line. Returns rows added."""
    have = read_device_sheet(path)
    missing = [r for r in rows if r.id not in have]
    if not missing:
        return 0
    lines = list(have.values())
    lines += [{"id": r.id, "test": r.test} for r in missing]
    order = {r.id: i for i, r in enumerate(rows)}
    lines.sort(key=lambda d: order.get((d.get("id") or "").strip().upper(), len(order)))
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.DictWriter(f, fieldnames=DEVICE_COLUMNS, extrasaction="ignore")
        w.writeheader()
        for d in lines:
            w.writerow({k: (d.get(k) or "") for k in DEVICE_COLUMNS})
    return len(missing)


def apply_device(rows: list[Row], sheet: dict[str, dict], warnings: list[str]) -> int:
    filled = 0
    for r in rows:
        d = sheet.get(r.id)
        if not d:
            continue
        try:
            r.device = device_result(d.get("result", ""))
        except InputError as e:
            warnings.append(f"{r.id}: {e}")
            continue
        r.device_date = (d.get("date") or "").strip()
        r.device_tester = (d.get("tester") or "").strip()
        r.device_notes = (d.get("notes") or "").strip()
        filled += r.device is not None
    return filled


# ---------------------------------------------------------------- everything together

def build(cfg: dict | None, scenes_dir: Path = SCENES_DIR) -> list[Row]:
    return degraded_rows() + robustness_rows() + scene_rows(scenes_dir) + wellbeing_rows(cfg)


def counts(rows: list[Row]) -> dict:
    c = {k: 0 for k in (PASS, LAPTOP, WAIT, FAIL)}
    for r in rows:
        c[r.result] += 1
    return c


def _cut(text: str, width: int) -> str:
    return text if len(text) <= width else text[: width - 3] + "..."


def to_screen(rows: list[Row], filled: int) -> str:
    out = ["QA matrix (Week 9): every test, on the laptop and on the device", "",
           f"Device results typed so far: {filled} of {len(rows)}", ""]
    for part, title in PARTS.items():
        out.append(f"{part}  {title}")
        out.append(f"  {'ID':<5}{'Test':<46}{'Laptop':<8}{'Device':<8}Result")
        for r in (r for r in rows if r.part == part):
            out.append(f"  {r.id:<5}{_cut(r.test, 44):<46}{r.laptop:<8}{r.device or '-':<8}{r.result}")
        out.append("")
    c = counts(rows)
    out.append("PASS = passed on the device. LAPTOP = passed here, not on the device yet.")
    out.append("WAIT = nothing to run yet (matrix.md says what for). FAIL = failed somewhere.")
    out.append("")
    out.append(f"RESULT: {'FAIL' if c[FAIL] else 'PASS'}  ({c[FAIL]} FAIL, {c[PASS]} PASS, "
               f"{c[LAPTOP]} LAPTOP, {c[WAIT]} WAIT, out of {len(rows)})")
    return "\n".join(out)


def _md(text: str) -> str:
    return (text or "").replace("|", "/").replace("\n", " ")


def to_markdown(rows: list[Row], filled: int, warnings: list[str]) -> str:
    c = counts(rows)
    out = ["# QA matrix (Week 9)", "",
           f"Made on {date.today().isoformat()} with `python -m qa.matrix`. "
           f"Device results typed: {filled} of {len(rows)} (qa/matrix/device_results.csv).", "",
           "| Result | Rows | Meaning |", "|---|---|---|",
           f"| PASS | {c[PASS]} | passed on the device |",
           f"| LAPTOP | {c[LAPTOP]} | passed on the laptop, not tested on the device yet |",
           f"| WAIT | {c[WAIT]} | nothing to run yet: see what it waits for |",
           f"| FAIL | {c[FAIL]} | failed on the laptop or on the device |", ""]
    if warnings:
        out += ["Problems in the device sheet:", ""] + [f"- {w}" for w in warnings] + [""]
    for part, title in PARTS.items():
        out += [f"## {part}. {title}", "",
                "| ID | Test | Must happen | Laptop | Device | Result | Details | Waits for |",
                "|---|---|---|---|---|---|---|---|"]
        for r in (r for r in rows if r.part == part):
            device = r.device or "-"
            if r.device and (r.device_date or r.device_notes):
                device += f" ({', '.join(x for x in (r.device_date, r.device_notes) if x)})"
            out.append(f"| {r.id} | {_md(r.test)} | {_md(r.must)} | {r.laptop} | {_md(device)} | **{r.result}** | "
                       f"{_md(r.laptop_detail)} | {_md(r.waits_for)} |")
        out.append("")
    return "\n".join(out)


def save(rows: list[Row], out_dir: Path, filled: int, warnings: list[str]) -> tuple[Path, Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    md, csv_path = out_dir / "matrix.md", out_dir / "matrix.csv"
    md.write_text(to_markdown(rows, filled, warnings) + "\n", encoding="utf-8")
    cols = ["id", "part", "test", "must", "laptop", "device", "result", "laptop_detail", "device_date",
            "device_tester", "device_notes", "waits_for"]
    with open(csv_path, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(cols)
        for r in rows:
            w.writerow([r.id, PARTS[r.part], r.test, r.must, r.laptop, r.device or "", r.result, r.laptop_detail,
                        r.device_date, r.device_tester, r.device_notes, r.waits_for])
    return md, csv_path


def _show(path: Path) -> str:
    try:
        return str(path.resolve().relative_to(Path.cwd().resolve()))
    except ValueError:
        return str(path)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="The QA matrix: every test, on the laptop and on the device.")
    ap.add_argument("--out", default=str(MATRIX_DIR), help="folder for matrix.md, matrix.csv and device_results.csv")
    ap.add_argument("--scenes", default=str(SCENES_DIR), help="folder with the hard scene recordings and labels.csv")
    ap.add_argument("--no-save", action="store_true", help="only print, write nothing")
    args = ap.parse_args(argv)
    try:
        from datalogger.config import load_config
        cfg = load_config()
    except Exception:                               # the wellbeing cases also run with the defaults
        cfg = None
    out_dir = Path(args.out)
    rows = build(cfg, Path(args.scenes))
    sheet_path = out_dir / "device_results.csv"
    warnings: list[str] = []
    filled = apply_device(rows, read_device_sheet(sheet_path), warnings)
    print(to_screen(rows, filled))
    for w in warnings:
        print(f"Device sheet: {w}")
    if not args.no_save:
        added = update_device_sheet(sheet_path, rows)
        md, csv_path = save(rows, out_dir, filled, warnings)
        print(f"\nSaved {_show(md)} and {csv_path.name}")
        if added:
            print(f"Device sheet: {added} new lines in {_show(sheet_path)} "
                  "(fill result, date, tester after each device test)")
    return 1 if counts(rows)[FAIL] else 0


if __name__ == "__main__":
    sys.exit(main())
