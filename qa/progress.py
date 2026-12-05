"""
Progress across the 3 rounds of the benchmark routes (Week 10): the same routes, walked in
Week 5, Week 8 and Week 10. Did the numbers get better?

    python -m qa.progress          # from dashboard/walk_results.csv -> qa/progress/progress.svg and progress.md
    python -m qa.progress --demo   # made-up rounds, written to a temporary folder

The rows come from the walk test report (python -m qa.walk_report FOLDER --round r1, r2, r3),
one per route plus an "All" row per round. Four small charts, the rounds along the bottom:
recall (R2, target 0.90), false alerts per 10 min (R4, target 2), p95 latency (R1, target
300 ms) and collisions. "All" is the bold line.
"""

from __future__ import annotations

import argparse
import sys
import tempfile
from datetime import date
from pathlib import Path

from dashboard.metrics import ROUNDS, ROUTES, WALK_COLUMNS, number, read_walk_results, targets, walk_metrics
from datalogger.config import REPO_ROOT
from qa.charts import line_panels

ROUTE_ROUNDS = ROUNDS[:3]                     # Round 1 (W5), Round 2 (W8), Round 3 (W10)
SHORT = ["Round 1 (W5)", "Round 2 (W8)", "Round 3 (W10)"]
OUT_DIR = REPO_ROOT / "qa" / "progress"
WALK_CSV = REPO_ROOT / "dashboard" / "walk_results.csv"
MEASURES = [("recall", "Recall of high-risk hazards (R2)"), ("false_per_10min", "False alerts per 10 min (R4)"),
            ("p95_ms", "p95 latency, ms (R1)"), ("collisions", "Collisions")]
DIGITS = {"recall": 2, "false_per_10min": 1, "p95_ms": 0, "collisions": 0}


def series(rows: list[dict], cfg: dict | None) -> dict:
    """{route: {measure: [value per round or None]}} for the routes that have at least one round."""
    t = targets(cfg)
    out: dict[str, dict] = {}
    for route in ROUTES:
        values = {m: [None] * 3 for m, _ in MEASURES}
        found = False
        for i, rnd in enumerate(ROUTE_ROUNDS):
            row = next((r for r in rows if r["route"] == route and r["round"] == rnd), None)
            if row is None:
                continue
            found = True
            m = walk_metrics(row, t)
            values["recall"][i] = m["recall"]
            values["false_per_10min"][i] = m["false_per_10min"]
            values["p95_ms"][i] = number(row.get("p95_ms"))
            values["collisions"][i] = number(row.get("collisions"))
        if found:
            out[route] = values
    return out


def chart(data: dict, cfg: dict | None) -> str:
    t = targets(cfg)
    routes = [r for r in ROUTES if r in data and r != "All"]
    slots = {"All": 1} | {r: i + 2 for i, r in enumerate(routes)}     # fixed order: All first, then A..E
    goal = {"recall": (t["recall_min"], f"target {t['recall_min']:g}"),
            "false_per_10min": (t["false_per_10min_max"], f"target {t['false_per_10min_max']:g}"),
            "p95_ms": (t["latency_p95_ms"], f"target {t['latency_p95_ms']:g} ms"), "collisions": None}
    floor = {"recall": 1, "false_per_10min": 2, "p95_ms": 100, "collisions": 2}
    panels = []
    for m, title in MEASURES:
        s = [(f"Route {r}", slots[r], data[r][m], False) for r in routes]
        if "All" in data:
            s.append(("All routes", 1, data["All"][m], True))
        panels.append({"title": title, "series": s, "target": goal[m], "floor": floor[m]})
    legend = ([("All routes", 1)] if "All" in data else []) + [(f"Route {r}", slots[r]) for r in routes]
    return line_panels("Benchmark routes: progress across the 3 rounds", SHORT, panels, legend)


def _cell(v, digits) -> str:
    return "-" if v is None else f"{v:.{digits}f}"


def to_markdown(data: dict) -> str:
    out = ["# Benchmark routes: progress across the 3 rounds", "",
           f"Made on {date.today().isoformat()} with `python -m qa.progress`, "
           "from dashboard/walk_results.csv.", "", "![Progress](progress.svg)", ""]
    for m, title in MEASURES:
        out += [f"## {title}", "", "| Route | " + " | ".join(SHORT) + " |", "|---|---|---|---|"]
        for route, values in data.items():
            name = "All routes" if route == "All" else f"Route {route}"
            out.append(f"| {name} | " + " | ".join(_cell(v, DIGITS[m]) for v in values[m]) + " |")
        out.append("")
    return "\n".join(out)


def make(rows: list[dict], cfg: dict | None, out_dir: Path) -> dict:
    data = series(rows, cfg)
    if data:
        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / "progress.svg").write_text(chart(data, cfg), encoding="utf-8")
        (out_dir / "progress.md").write_text(to_markdown(data) + "\n", encoding="utf-8")
    return data


def demo_rows() -> list[dict]:
    made = {  # route: (round: walks, minutes, hits, late, misses, false_alerts, collisions, p95)
        "A": [(2, 12, 15, 2, 2, 4, 2, 260), (2, 12, 17, 1, 1, 3, 1, 230), (2, 12, 18, 1, 0, 2, 0, 210)],
        "B": [(2, 11, 13, 2, 3, 5, 3, 280), (2, 11, 15, 2, 1, 3, 1, 250), (2, 11, 17, 1, 0, 2, 1, 220)],
        "C": [(2, 13, 14, 1, 2, 3, 1, 270), (2, 13, 16, 1, 1, 2, 1, 240), (2, 13, 17, 0, 1, 1, 0, 215)],
    }
    rows = []
    for route, rounds in made.items():
        for rnd, v in zip(ROUTE_ROUNDS, rounds):
            rows.append(dict(zip(WALK_COLUMNS, [route, rnd, *map(str, v), ""])))
    for i, rnd in enumerate(ROUTE_ROUNDS):                 # the All row adds the routes up
        sums = [sum(made[r][i][k] for r in made) for k in range(7)]
        p95 = max(made[r][i][7] for r in made)
        rows.append(dict(zip(WALK_COLUMNS, ["All", rnd, *map(str, sums), str(p95), ""])))
    return rows


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Progress across the 3 rounds of the benchmark routes.")
    ap.add_argument("--csv", default=str(WALK_CSV), help="the walk results (default dashboard/walk_results.csv)")
    ap.add_argument("--out", default=str(OUT_DIR), help="where to write progress.svg and progress.md")
    ap.add_argument("--demo", action="store_true", help="made-up rounds, written to a temporary folder")
    args = ap.parse_args(argv)
    try:
        from datalogger.config import load_config
        cfg = load_config()
    except Exception:
        cfg = None
    if args.demo:
        out_dir = Path(tempfile.mkdtemp(prefix="progress_demo_"))
        rows = demo_rows()
    else:
        out_dir, rows = Path(args.out), read_walk_results(args.csv)
    data = make(rows, cfg, out_dir)
    if not data:
        print("No route rounds yet in the walk results. They come from:")
        print("  python -m qa.walk_report FOLDER --round r1   (then r2, r3)")
        return 1
    base = data.get("All") or next(iter(data.values()))
    rounds_done = sum(any(base[m][i] is not None for m, _ in MEASURES) for i in range(3))
    print(f"Progress across the route rounds: {', '.join('All routes' if r == 'All' else 'route ' + r for r in data)}"
          f" ({rounds_done} of 3 rounds have numbers)")
    if "All" in data:
        for m, title in MEASURES:
            vals = "  ".join(f"{s}: {_cell(v, DIGITS[m])}" for s, v in zip(SHORT, data["All"][m]))
            print(f"  {title:<34} {vals}")
    print(f"\nSaved {out_dir / 'progress.svg'} and progress.md" + ("  (demo, made-up numbers)" if args.demo else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
