"""
Final evaluation report (Week 12): every requirement of the TDR in one table, with its number,
the 95% confidence interval, and met / not met / no data yet. Dr Khaled reviews it.

    python -m qa.final_report                                     # qa/final/report.md
    python -m qa.final_report --user-test D:\\GRADUATION\\user_test ^
                              --wellbeing D:\\GRADUATION\\wellbeing_field --db D:\\GRADUATION\\pi_data\\visionpath.db
    python -m qa.final_report --demo                              # made-up numbers, written to a temporary folder

Where each number comes from:
    R2, R4           dashboard/walk_results.csv (the walk test report fills it): the latest route
                     round with numbers, the "All" row (or the routes added up)
    R13              the user test folder (--user-test), the same analysis as python -m qa.user_test
    the others       qa/final/results.csv: each owner types their result on their line
                       successes + trials  -> a proportion, with the Wilson 95% interval
                       events + hours      -> a rate, with the exact Poisson 95% interval
                       value (+ ci_low, ci_high if they have them) -> a measured number
                       passed (yes / no)   -> a pass-or-fail check
                     A line filled in results.csv wins over the walk results (an owner's official number).
    Wellbeing        the wellbeing field folder (--wellbeing, with --db): false alarms and delivery
    Ablations        qa/final/ablations.csv: the full system against the system with one part off
    QA matrix        qa/matrix/matrix.csv (python -m qa.matrix)

Status: MET, MET (CI crosses) = the number meets the target but its 95% interval reaches the other
side (more trials would settle it), NOT MET, NO DATA.
"""

from __future__ import annotations

import argparse
import csv
import shutil
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

from dashboard.metrics import ROUNDS, read_walk_results, number as cell_number
from datalogger.config import REPO_ROOT
from qa import stats
from qa.walk_report import InputError

FINAL_DIR = REPO_ROOT / "qa" / "final"
RESULTS = "results.csv"
ABLATIONS = "ablations.csv"
MATRIX_CSV = REPO_ROOT / "qa" / "matrix" / "matrix.csv"
WALK_CSV = REPO_ROOT / "dashboard" / "walk_results.csv"
RESULT_COLUMNS = ["id", "successes", "trials", "events", "hours", "value", "ci_low", "ci_high", "passed",
                  "evidence", "notes"]
ABLATION_COLUMNS = ["comparison", "metric", "better", "full", "ablated", "n", "owner", "notes"]
MET, MET_UNSURE, NOT_MET, NO_DATA = "MET", "MET (CI crosses)", "NOT MET", "NO DATA"
ROUTE_ROUNDS_NEWEST_FIRST = ["Round 3 (W10)", "Round 2 (W8)", "Round 1 (W5)"]


@dataclass
class Req:
    id: str
    name: str
    target: str
    kind: str              # value_max value_min prop_min count_min rate_max zero all check r13
    limit: float | None
    owner: str
    unit: str = ""
    per: float = 1.0       # rate_max: events per `per` hours


REQUIREMENTS = [
    Req("R1", "Alert latency", "p95 <= 300 ms (240 fps video, 50 trials)", "value_max", 300, "Tasneem", "ms"),
    Req("R2", "Hazard recall", ">= 0.90 of high-risk hazards alerted before 2 m", "prop_min", 0.90, "Talal"),
    Req("R3", "Unknown obstacles", ">= 27 of 30 out-of-class trials at 1-3 m", "count_min", 27, "Talal"),
    Req("R4", "False alerts", "<= 2 per 10 min of walking", "rate_max", 2, "Yasmin", "per 10 min", 10 / 60),
    Req("R5", "Fail-safe independence", "buzzer with the pipeline killed, the Pi frozen and off", "check", None,
        "Malak Emad"),
    Req("R6a", "Fall recall", ">= 0.95 of simulated falls", "prop_min", 0.95, "Malak Ibrahim"),
    Req("R6b", "False fall dispatches", "<= 1 per 8 h of daily activity", "rate_max", 1, "Malak Ibrahim", "per 8 h",
        8.0),
    Req("R7a", "Emergency delivery time", "caregiver alerted <= 30 s with network", "value_max", 30, "Abdelrahman",
        "s"),
    Req("R7b", "Silent failures", "0 in 100 dispatch trials", "zero", None, "Abdelrahman"),
    Req("R8", "Battery life", ">= 8 h typical use", "value_min", 8, "Malak Emad", "h"),
    Req("R9", "Thermal", "no throttling in a 2 h outdoor soak", "zero", None, "Malak Emad"),
    Req("R10", "Indoor drift", "<= 5% of distance walked", "value_max", 5, "Mariam", "%"),
    Req("R11", "Privacy", "no raw video leaves the device", "check", None, "Abdelrahman"),
    Req("R12a", "Soak", "30 min soak with no crash", "zero", None, "Tasneem"),
    Req("R12b", "Clean boots", "10 of 10 clean boots after hard power pulls", "all", 10, "Tasneem"),
    Req("R13", "Usability", "fewer collisions with cane + device than cane alone; SUS >= 68", "r13", 68, "Yasmin"),
    Req("R14", "Voice", ">= 0.90 command accuracy in street noise", "prop_min", 0.90, "Mostafa"),
    Req("R15", "Worn mass", "<= 1.2 kg", "value_max", 1.2, "Malak Emad", "kg"),
    Req("R16", "Dust and splash", "works after light rain and dust", "check", None, "Malak Emad"),
    Req("R17", "Sensor coverage", "every high-risk class covered by >= 1 sensor", "check", None,
        "Malak Emad, Talal"),
]

ABLATION_TEMPLATE = [
    ["Fusion vs camera only", "recall in darkness", "higher", "", "", "", "Tasneem", ""],
    ["Fusion vs ultrasonic only", "recall", "higher", "", "", "", "Tasneem", ""],
    ["Depth confidence weighting on vs off", "false alerts per 10 min", "lower", "", "", "", "Tasneem", ""],
    ["INT8 vs FP16 model", "recall", "higher", "", "", "", "Talal", "and the latency in ms"],
    ["Familiar-route reduction on vs off", "spoken alerts per walk", "lower", "", "", "", "Yasmin", ""],
]


@dataclass
class Row:
    req: Req
    status: str = NO_DATA
    value: str = "-"
    ci: str = "-"
    source: str = ""
    notes: list[str] = field(default_factory=list)


# ---------------------------------------------------------------- reading the inputs

def _num(text, what, whole=False):
    t = (text or "").strip().replace(",", ".")
    if not t:
        return None
    try:
        v = float(t)
    except ValueError:
        raise InputError(f"{what}: {text!r} is not a number") from None
    if whole and not v.is_integer():
        raise InputError(f"{what}: {text!r} should be a whole number")
    return v


def _yes_no(text, what):
    t = (text or "").strip().lower()
    if not t:
        return None
    if t in {"yes", "y", "pass", "ok", "نعم", "اه", "نجح"}:
        return True
    if t in {"no", "n", "fail", "لا", "فشل"}:
        return False
    raise InputError(f"{what}: {text!r} should be yes or no")


def read_csv(path: Path) -> list[dict]:
    if not path.is_file():
        return []
    with path.open(encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def write_templates(folder: Path) -> list[Path]:
    """results.csv and ablations.csv with every line ready to fill. Never overwrites."""
    folder.mkdir(parents=True, exist_ok=True)
    made = []
    p = folder / RESULTS
    if not p.exists():
        with p.open("w", encoding="utf-8-sig", newline="") as f:
            w = csv.writer(f)
            w.writerow(RESULT_COLUMNS)
            for r in REQUIREMENTS:
                if r.kind != "r13":
                    w.writerow([r.id] + [""] * (len(RESULT_COLUMNS) - 2) + [f"{r.name} ({r.owner}): {r.target}"])
        made.append(p)
    p = folder / ABLATIONS
    if not p.exists():
        with p.open("w", encoding="utf-8-sig", newline="") as f:
            w = csv.writer(f)
            w.writerow(ABLATION_COLUMNS)
            w.writerows(ABLATION_TEMPLATE)
        made.append(p)
    return made


# ---------------------------------------------------------------- judging one requirement

def _fmt(v, digits=2) -> str:
    if v is None:
        return "-"
    if float(v).is_integer() and digits <= 2 and abs(v) >= 10:
        return f"{v:.0f}"
    return f"{v:.{digits}f}"


def judge(req: Req, line: dict) -> Row:
    """One requirement from its results.csv line (and the auto sources merged into it)."""
    row = Row(req, source=line.get("_source", "results.csv") if line else "")
    if not line:
        return row
    where = f"results.csv, {req.id}"
    k = _num(line.get("successes"), f"{where}, successes", whole=True)
    n = _num(line.get("trials"), f"{where}, trials", whole=True)
    ev = _num(line.get("events"), f"{where}, events", whole=True)
    hours = _num(line.get("hours"), f"{where}, hours")
    val = _num(line.get("value"), f"{where}, value")
    lo = _num(line.get("ci_low"), f"{where}, ci_low")
    hi = _num(line.get("ci_high"), f"{where}, ci_high")
    passed = _yes_no(line.get("passed"), f"{where}, passed")
    if line.get("notes"):
        row.notes.append(line["notes"].strip())
    if line.get("evidence"):
        row.notes.append(f"evidence: {line['evidence'].strip()}")

    def decide(ok_point: bool, ok_far: bool | None):
        row.status = (MET if ok_far or ok_far is None else MET_UNSURE) if ok_point else NOT_MET

    if req.kind in ("value_max", "value_min"):
        if val is None:
            return row
        better = (lambda x: x <= req.limit) if req.kind == "value_max" else (lambda x: x >= req.limit)
        row.value = f"{_fmt(val)} {req.unit}".strip()
        far = None
        if lo is not None and hi is not None:
            row.ci = f"{_fmt(lo)} to {_fmt(hi)}"
            far = better(hi) if req.kind == "value_max" else better(lo)
        decide(better(val), far)
    elif req.kind in ("prop_min", "count_min"):
        if k is None or not n:
            return row
        p, plo, phi = stats.wilson(int(k), int(n))
        row.value = f"{int(k)} of {int(n)} ({p:.2f})"
        row.ci = f"{plo:.2f} to {phi:.2f}"
        if req.kind == "prop_min":
            decide(p >= req.limit, plo >= req.limit)
        else:
            decide(k >= req.limit, None)
    elif req.kind == "rate_max":
        if ev is None or not hours:
            return row
        v, rlo, rhi = stats.rate(int(ev), hours, req.per)
        row.value = f"{v:.2f} {req.unit} ({int(ev)} in {hours:g} h)"
        row.ci = f"{rlo:.2f} to {rhi:.2f}"
        decide(v <= req.limit, rhi <= req.limit)
    elif req.kind == "zero":
        if ev is None:
            return row
        extra = f" in {int(n)} trials" if n else (f" in {hours:g} h" if hours else "")
        row.value = f"{int(ev)}{extra}"
        if n:
            _, plo, phi = stats.wilson(int(ev), int(n))
            row.ci = f"{plo:.3f} to {phi:.3f} (rate)"
        row.status = MET if ev == 0 else NOT_MET
        if req.id == "R7b" and ev == 0 and n is not None and n < 100:
            row.status = MET_UNSURE
            row.notes.append(f"only {int(n)} trials, the TDR asks 100")
    elif req.kind == "all":
        if k is None or not n:
            return row
        row.value = f"{int(k)} of {int(n)}"
        row.status = MET if k == n and n >= req.limit else NOT_MET
    elif req.kind == "check":
        if passed is None:
            return row
        row.value = "yes" if passed else "no"
        row.status = MET if passed else NOT_MET
    return row


def from_walks(walk_rows: list[dict]) -> tuple[dict, dict, dict, str | None]:
    """results-like lines for R1, R2 and R4 from the newest route round with numbers."""
    for rnd in ROUTE_ROUNDS_NEWEST_FIRST:
        rows = [r for r in walk_rows if r.get("round") == rnd and cell_number(r.get("hits")) is not None]
        if not rows:
            continue
        alls = [r for r in rows if (r.get("route") or "").strip().lower() == "all"]
        use = alls[:1] or [r for r in rows if (r.get("route") or "").strip().lower() != "all"]
        tot = lambda k: sum(cell_number(r.get(k)) or 0 for r in use)
        hits, late, misses = tot("hits"), tot("late"), tot("misses")
        minutes, false = tot("minutes_walked"), tot("false_alerts")
        p95s = [cell_number(r.get("p95_ms")) for r in use if cell_number(r.get("p95_ms")) is not None]
        src = f"walk results, {rnd}"
        r2 = {"successes": str(int(hits)), "trials": str(int(hits + late + misses)), "_source": src,
              "notes": f"{int(late)} late, {int(misses)} missed"}
        r4 = {"events": str(int(false)), "hours": str(minutes / 60), "_source": src,
              "notes": f"{int(false)} false alerts in {minutes:g} min"} if minutes else {}
        r1 = {"value": str(max(p95s)), "_source": f"{src} (device log)",
              "notes": "from the device log; the official R1 is the 240 fps video"} if p95s else {}
        return r1, r2, r4, rnd
    return {}, {}, {}, None


def r13_row(req: Req, folder: Path | None) -> Row:
    row = Row(req)
    if folder is None:
        row.notes.append("give --user-test FOLDER")
        return row
    from qa import user_test
    r = user_test.report(Path(folder))
    row.source = f"user test, {Path(folder).name}"
    d_mean, d_low, d_high = r["diff"]
    s_mean, s_low, s_high = r["sus_ci"]
    if not r["done"]:
        row.notes.append("nobody finished both walks yet")
        return row
    row.value = (f"{d_mean:.2f} fewer collisions per participant (n = {len(r['done'])}); "
                 f"SUS {s_mean:.1f}" if r["sus"] else f"{d_mean:.2f} fewer collisions (n = {len(r['done'])})")
    ci = [] if d_low is None else [f"collisions {d_low:.2f} to {d_high:.2f}"]
    ci += [] if s_low is None else [f"SUS {s_low:.1f} to {s_high:.1f}"]
    row.ci = "; ".join(ci) or "-"
    if r["met"]:
        row.status = MET if s_low is None or s_low >= req.limit else MET_UNSURE
    elif r["collisions_met"] is None or r["sus_met"] is None:
        row.status = NO_DATA
    elif r["collisions_met"] == "unsure" and r["sus_met"]:
        row.status = MET_UNSURE
    else:
        row.status = NOT_MET
    row.notes += r["warnings"][:3]
    return row


def build(results_dir: Path, walk_csv: Path, user_test_dir: Path | None, wellbeing: tuple | None,
          matrix_csv: Path) -> dict:
    lines = {(l.get("id") or "").strip(): l for l in read_csv(results_dir / RESULTS)}
    filled = lambda l: any((l.get(c) or "").strip() for c in RESULT_COLUMNS[1:9])
    r1, r2, r4, rnd = from_walks(read_walk_results(walk_csv))
    auto = {"R1": r1, "R2": r2, "R4": r4}
    rows = []
    for req in REQUIREMENTS:
        if req.kind == "r13":
            rows.append(r13_row(req, user_test_dir))
            continue
        line = lines.get(req.id, {})
        if not filled(line) and auto.get(req.id):
            line = auto[req.id]
        rows.append(judge(req, line if filled(line) else {}))
    well = None
    if wellbeing:
        from qa import wellbeing_field
        well = wellbeing_field.report(Path(wellbeing[0]), Path(wellbeing[1]))
    matrix = {}
    for r in read_csv(matrix_csv):
        matrix[r.get("result", "")] = matrix.get(r.get("result", ""), 0) + 1
    ablations = []
    for i, a in enumerate(read_csv(results_dir / ABLATIONS), 2):
        full = _num(a.get("full"), f"ablations.csv line {i}, full")
        cut = _num(a.get("ablated"), f"ablations.csv line {i}, ablated")
        better = (a.get("better") or "").strip().lower()
        verdict = "-"
        if full is not None and cut is not None:
            if full == cut:
                verdict = "no difference"
            elif better in ("higher", "lower"):
                good = full > cut if better == "higher" else full < cut
                verdict = "the full system is better" if good else "the part does not help here"
        ablations.append({**a, "_verdict": verdict})
    return {"rows": rows, "round": rnd, "wellbeing": well, "matrix": matrix, "ablations": ablations}


# ---------------------------------------------------------------- output

def counts(rows):
    out = {s: 0 for s in (MET, MET_UNSURE, NOT_MET, NO_DATA)}
    for r in rows:
        out[r.status] += 1
    return out


def to_screen(rep: dict) -> str:
    c = counts(rep["rows"])
    out = ["Final evaluation report (Week 12): the TDR requirements", "",
           f"  {'ID':<6}{'Requirement':<26}{'Status':<18}Value"]
    for r in rep["rows"]:
        out.append(f"  {r.req.id:<6}{r.req.name:<26}{r.status:<18}{r.value}")
    out += ["", f"{len(rep['rows'])} requirements: {c[MET]} met, {c[MET_UNSURE]} met but the CI crosses, "
                f"{c[NOT_MET]} not met, {c[NO_DATA]} no data yet"]
    if rep["wellbeing"]:
        from qa import wellbeing_field
        out += ["", "Wellbeing check in the field:"] + ["  " + l for l in wellbeing_field.lines(rep["wellbeing"])]
    if rep["matrix"]:
        out += ["", "QA matrix: " + ", ".join(f"{k} {v}" for k, v in sorted(rep["matrix"].items()))]
    return "\n".join(out)


def to_markdown(rep: dict) -> str:
    c = counts(rep["rows"])
    out = ["# Final evaluation report", "",
           "Made by `python -m qa.final_report`. Every number carries its 95% confidence interval where it has "
           "one (Wilson for proportions, exact Poisson for rates, t for means). Status: MET; MET (CI crosses) = "
           "the number meets the target but its interval reaches past it; NOT MET; NO DATA.", "",
           f"**{len(rep['rows'])} requirements: {c[MET]} met, {c[MET_UNSURE]} met but the CI crosses, "
           f"{c[NOT_MET]} not met, {c[NO_DATA]} no data yet.**", "",
           "## Requirements", "",
           "| ID | Requirement | Target | Owner | Value | 95% CI | Status | Source and notes |",
           "|---|---|---|---|---|---|---|---|"]
    for r in rep["rows"]:
        notes = "; ".join(([r.source] if r.source else []) + r.notes).replace("|", "/") or "-"
        out.append(f"| {r.req.id} | {r.req.name} | {r.req.target} | {r.req.owner} | {r.value} | {r.ci} | "
                   f"**{r.status}** | {notes} |")
    r13 = next(r for r in rep["rows"] if r.req.id == "R13")
    out += ["", "## Cane comparison (R13)", "",
            f"{r13.value if r13.value != '-' else 'No data yet.'} 95% CI: {r13.ci}. Status: **{r13.status}**. "
            "The full analysis (order effect, sign test, every participant) is in the user test folder's report.md."]
    out += ["", "## Ablations", "", "| Comparison | Metric | Full system | Part off | n | Owner | Result |",
            "|---|---|---|---|---|---|---|"]
    for a in rep["ablations"]:
        out.append(f"| {a.get('comparison', '')} | {a.get('metric', '')} | {a.get('full') or '-'} | "
                   f"{a.get('ablated') or '-'} | {a.get('n') or '-'} | {a.get('owner', '')} | {a['_verdict']} |")
    if not rep["ablations"]:
        out.append("| No ablations yet (qa/final/ablations.csv) | | | | | | |")
    if rep["wellbeing"]:
        from qa import wellbeing_field
        out += ["", "## Wellbeing check in the field", "", "```", *wellbeing_field.lines(rep["wellbeing"]), "```"]
    out += ["", "## QA matrix", ""]
    out.append(", ".join(f"{k} {v}" for k, v in sorted(rep["matrix"].items())) + ". Details: qa/matrix/matrix.md."
               if rep["matrix"] else "Run `python -m qa.matrix` first.")
    return "\n".join(out) + "\n"


# ---------------------------------------------------------------- demo

DEMO_RESULTS = {
    "R1": {"value": "212", "ci_low": "198", "ci_high": "231", "evidence": "240 fps video, 50 trials"},
    "R3": {"successes": "28", "trials": "30"},
    "R5": {"passed": "yes"},
    "R6a": {"successes": "38", "trials": "40"},
    "R6b": {"events": "1", "hours": "42"},
    "R7a": {"value": "11", "notes": "slowest of 100 trials"},
    "R7b": {"events": "0", "trials": "100"},
    "R8": {"value": "8.6"},
    "R9": {"events": "0", "hours": "2"},
    "R12a": {"events": "0", "hours": "0.5"},
    "R12b": {"successes": "10", "trials": "10"},
    "R14": {"successes": "172", "trials": "200"},
    "R15": {"value": "1.15"},
}


def demo(tmp: Path) -> dict:
    from dashboard.metrics import WALK_COLUMNS
    from qa import progress, user_test, wellbeing_field
    final = tmp / "final"
    write_templates(final)
    rows = read_csv(final / RESULTS)
    for r in rows:
        r.update(DEMO_RESULTS.get(r["id"], {}))
    with (final / RESULTS).open("w", encoding="utf-8-sig", newline="") as f:
        w = csv.DictWriter(f, fieldnames=RESULT_COLUMNS)
        w.writeheader()
        w.writerows(rows)
    abl = read_csv(final / ABLATIONS)
    for a, (full, cut, n) in zip(abl, [("0.91", "0.62", "45"), ("0.91", "0.74", "45"), ("1.4", "2.3", "36 min"),
                                      ("0.93", "0.94", "120"), ("5", "9", "2 walks")]):
        a.update(full=full, ablated=cut, n=n)
    with (final / ABLATIONS).open("w", encoding="utf-8-sig", newline="") as f:
        w = csv.DictWriter(f, fieldnames=ABLATION_COLUMNS)
        w.writeheader()
        w.writerows(abl)
    walk_csv = tmp / "walk_results.csv"
    with walk_csv.open("w", encoding="utf-8", newline="") as f:
        w = csv.DictWriter(f, fieldnames=WALK_COLUMNS)
        w.writeheader()
        w.writerows(progress.demo_rows())
    user_test.demo(tmp)
    db, sheet = wellbeing_field.demo(tmp / "wellbeing")
    matrix = tmp / "matrix.csv"
    shutil.copy(MATRIX_CSV, matrix) if MATRIX_CSV.is_file() else matrix.write_text("result\n", encoding="utf-8")
    return build(final, walk_csv, tmp / "user_test_demo", (sheet, db), matrix)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="The final evaluation report: every TDR requirement, with its CI.")
    ap.add_argument("--user-test", help="the user test folder (R13)")
    ap.add_argument("--wellbeing", help="the wellbeing field folder (needs --db)")
    ap.add_argument("--db", help="the database copied from the Pi (for --wellbeing)")
    ap.add_argument("--results", default=str(FINAL_DIR), help="folder with results.csv and ablations.csv")
    ap.add_argument("--demo", action="store_true", help="made-up numbers: try it without changing anything")
    args = ap.parse_args(argv)
    try:
        if args.demo:
            with tempfile.TemporaryDirectory() as tmp:
                rep = demo(Path(tmp))
                print(to_screen(rep))
                print("\nDemo only: made-up numbers, nothing of yours was changed.")
            return 0
        folder = Path(args.results)
        made = write_templates(folder)
        for p in made:
            print(f"Made {p}: each owner types their result on their line.")
        if args.wellbeing and not args.db:
            ap.error("--wellbeing needs --db (the database copied from the Pi)")
        rep = build(folder, WALK_CSV, Path(args.user_test) if args.user_test else None,
                    (args.wellbeing, args.db) if args.wellbeing else None, MATRIX_CSV)
    except InputError as e:
        print(f"Problem in a sheet: {e}", file=sys.stderr)
        return 2
    print(to_screen(rep))
    out = folder / "report.md"
    out.write_text(to_markdown(rep), encoding="utf-8")
    print(f"\nSaved {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
