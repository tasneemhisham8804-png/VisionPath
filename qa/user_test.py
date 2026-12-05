"""
User test, R13 (Week 10): is the cane with the device better than the cane alone?

    python -m qa.user_test --new D:\\GRADUATION\\user_test --participants 10   # the 4 sheets, order already balanced
    (fill them in Excel during the test)
    python -m qa.user_test D:\\GRADUATION\\user_test                          # the report
    python -m qa.user_test --demo                                           # try it on made-up data

R13 (TDR): fewer collisions with the cane and the device than with the cane alone, and SUS >= 68.
Within-subject: every participant walks the same fixed course twice, once with the cane alone and
once with the cane and the device. Counterbalanced: half start with the cane alone, half with the
device, so getting used to the course does not decide the result. Every participant gets a cane
familiarization session first.

The four sheets (one CSV each, Excel opens them):
  course.csv        the fixed course, written down BEFORE the first participant and never changed:
                    obstacle, level (ground or overhead), what, distance_m, side (L/A/R), height_cm,
                    size_cm, photo, notes
  participants.csv  participant, first (cane or device: already filled, balanced at random),
                    cane_training (yes/no), consent (yes/no), notes
  trials.csv        two lines per participant, in their order: participant, walk (1 or 2),
                    condition, collisions, minutes, notes
  sus.csv           the 10 SUS answers after the walk with the device (1 = strongly disagree ..
                    5 = strongly agree): participant, q1 .. q10, notes

Outputs, in the same folder: report.md and collisions.svg (one line per participant).
Exit code: 0 R13 met, 1 not met (or not sure yet), 2 a problem in the sheets.
"""

from __future__ import annotations

import argparse
import csv
import math
import random
import sys
import tempfile
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path

from qa.charts import paired_chart
from qa.walk_report import InputError, read_sheet

COURSE_COLUMNS = ["obstacle", "level", "what", "distance_m", "side", "height_cm", "size_cm", "photo", "notes"]
PARTICIPANT_COLUMNS = ["participant", "first", "cane_training", "consent", "notes"]
TRIAL_COLUMNS = ["participant", "walk", "condition", "collisions", "minutes", "notes"]
SUS_COLUMNS = ["participant"] + [f"q{i}" for i in range(1, 11)] + ["notes"]
SHEETS = {"course.csv": COURSE_COLUMNS, "participants.csv": PARTICIPANT_COLUMNS, "trials.csv": TRIAL_COLUMNS,
          "sus.csv": SUS_COLUMNS}

SUS_TARGET = 68.0
CANE, DEVICE = "cane", "device"
LABEL = {CANE: "Cane alone", DEVICE: "Cane + device"}

# The 10 SUS statements (Brooke, 1996), with "the device" for "the system".
SUS_ITEMS = [
    "I think that I would like to use the device frequently.",
    "I found the device unnecessarily complex.",
    "I thought the device was easy to use.",
    "I think that I would need the support of a technical person to be able to use the device.",
    "I found the various functions in the device were well integrated.",
    "I thought there was too much inconsistency in the device.",
    "I would imagine that most people would learn to use the device very quickly.",
    "I found the device very cumbersome to use.",
    "I felt very confident using the device.",
    "I needed to learn a lot of things before I could get going with the device.",
]

WORDS = {
    CANE: {"cane", "cane alone", "c", "عصاية", "عصاة", "العصاية"},
    DEVICE: {"device", "cane+device", "cane + device", "device+cane", "both", "d", "جهاز", "الجهاز", "عصاية+جهاز"},
    "ground": {"ground", "g", "floor", "أرض", "ارض", "تحت"},
    "overhead": {"overhead", "o", "head", "high", "فوق", "علوي"},
    "yes": {"yes", "y", "ok", "done", "نعم", "اه", "ايوه", "تم"},
    "no": {"no", "n", "لا"},
}

# Two-sided 95% t values by degrees of freedom (a df between two rows uses the smaller one: safer).
T95 = {1: 12.706, 2: 4.303, 3: 3.182, 4: 2.776, 5: 2.571, 6: 2.447, 7: 2.365, 8: 2.306, 9: 2.262, 10: 2.228,
       11: 2.201, 12: 2.179, 13: 2.160, 14: 2.145, 15: 2.131, 16: 2.120, 17: 2.110, 18: 2.101, 19: 2.093,
       20: 2.086, 21: 2.080, 22: 2.074, 23: 2.069, 24: 2.064, 25: 2.060, 26: 2.056, 27: 2.052, 28: 2.048,
       29: 2.045, 30: 2.042, 40: 2.021, 60: 2.000, 120: 1.980}


def word(text: str, kinds: tuple[str, ...], what: str) -> str | None:
    t = (text or "").strip().lower()
    if not t:
        return None
    for kind in kinds:
        if t in WORDS[kind]:
            return kind
    raise InputError(f"{what}: {text!r} should be {' or '.join(kinds)}")


def number(text: str, what: str, whole: bool = False) -> float | None:
    t = (text or "").strip().replace(",", ".")
    if not t:
        return None
    try:
        v = float(t)
    except ValueError:
        raise InputError(f"{what}: {text!r} is not a number") from None
    if v < 0 or (whole and not v.is_integer()):
        raise InputError(f"{what}: {text!r} should be a whole number, 0 or more" if whole
                         else f"{what}: {text!r} cannot be negative")
    return v


# ---------------------------------------------------------------- statistics (standard library only)

def t95(df: int) -> float:
    if df <= 0:
        return math.nan
    if df in T95:
        return T95[df]
    smaller = [k for k in T95 if k < df]
    return T95[max(smaller)] if df <= 120 else 1.960


def mean_ci(values: list[float]) -> tuple[float, float | None, float | None]:
    """Mean and its 95% confidence interval (t distribution). The interval needs 2 values or more."""
    n = len(values)
    if n == 0:
        return math.nan, None, None
    m = sum(values) / n
    if n < 2:
        return m, None, None
    sd = math.sqrt(sum((v - m) ** 2 for v in values) / (n - 1))
    half = t95(n - 1) * sd / math.sqrt(n)
    return m, m - half, m + half


def sign_test(diffs: list[float]) -> tuple[int, int, int, float]:
    """(better, worse, same, two-sided p). Exact binomial; ties left out."""
    better = sum(d > 0 for d in diffs)
    worse = sum(d < 0 for d in diffs)
    same = len(diffs) - better - worse
    n = better + worse
    if n == 0:
        return better, worse, same, 1.0
    k = min(better, worse)
    p = 2 * sum(math.comb(n, i) for i in range(k + 1)) / 2 ** n
    return better, worse, same, min(1.0, p)


def sus_score(answers: list[int]) -> float:
    """Standard SUS: odd items (answer - 1), even items (5 - answer), the sum x 2.5. 0 .. 100."""
    if len(answers) != 10 or any(a not in (1, 2, 3, 4, 5) for a in answers):
        raise ValueError("SUS needs 10 answers from 1 to 5")
    return 2.5 * sum((a - 1) if i % 2 == 0 else (5 - a) for i, a in enumerate(answers))


# ---------------------------------------------------------------- the sheets

def balanced_order(n: int, seed: int) -> list[str]:
    """Half start with the cane alone, half with the device (one more cane-first when n is odd), at random."""
    order = [CANE if i % 2 == 0 else DEVICE for i in range(n)]
    random.Random(seed).shuffle(order)
    return order


def new_folder(folder: Path, n: int, seed: int) -> list[Path]:
    """The 4 sheets, participants and their order already in. Never overwrites."""
    if n < 2:
        raise InputError("at least 2 participants")
    folder.mkdir(parents=True, exist_ok=True)
    paths = [folder / name for name in SHEETS]
    for p in paths:
        if p.exists():
            raise InputError(f"{p} already exists, so nothing was changed")
    people = [f"P{i:02d}" for i in range(1, n + 1)]
    order = balanced_order(n, seed)
    rows = {
        "course.csv": [],
        "participants.csv": [[p, first, "", "", ""] for p, first in zip(people, order)],
        "trials.csv": [row for p, first in zip(people, order)
                       for row in ([p, 1, first, "", "", ""], [p, 2, DEVICE if first == CANE else CANE, "", "", ""])],
        "sus.csv": [[p] + [""] * 11 for p in people],
    }
    for p in paths:
        with open(p, "w", newline="", encoding="utf-8-sig") as f:
            w = csv.writer(f)
            w.writerow(SHEETS[p.name])
            w.writerows(rows[p.name])
    return paths


@dataclass
class Person:
    id: str
    first: str | None = None
    trained: bool | None = None
    consent: bool | None = None
    walks: dict = field(default_factory=dict)      # condition -> {"walk", "collisions", "minutes"}
    sus: float | None = None

    @property
    def complete(self) -> bool:
        return all(self.walks.get(c, {}).get("collisions") is not None for c in (CANE, DEVICE))


def load(folder: Path) -> tuple[list[dict], dict[str, Person], list[str]]:
    warnings: list[str] = []
    course = read_sheet(folder / "course.csv", COURSE_COLUMNS)
    for i, row in enumerate(course, 2):
        row["level"] = word(row.get("level"), ("ground", "overhead"), f"course.csv line {i}, level")
    people: dict[str, Person] = {}
    for i, row in enumerate(read_sheet(folder / "participants.csv", PARTICIPANT_COLUMNS), 2):
        pid = row["participant"].strip().upper()
        if not pid:
            continue
        where = f"participants.csv line {i}"
        people[pid] = Person(pid, word(row.get("first"), (CANE, DEVICE), f"{where}, first"),
                             None if not row.get("cane_training") else
                             word(row["cane_training"], ("yes", "no"), f"{where}, cane_training") == "yes",
                             None if not row.get("consent") else
                             word(row["consent"], ("yes", "no"), f"{where}, consent") == "yes")
    for i, row in enumerate(read_sheet(folder / "trials.csv", TRIAL_COLUMNS), 2):
        where = f"trials.csv line {i}"
        pid = row["participant"].strip().upper()
        if pid not in people:
            raise InputError(f"{where}: {pid or 'a blank participant'} is not in participants.csv")
        cond = word(row.get("condition"), (CANE, DEVICE), f"{where}, condition")
        if cond is None:
            raise InputError(f"{where}: condition is blank (cane or device)")
        if cond in people[pid].walks:
            raise InputError(f"{where}: {pid} has two {cond} walks")
        walk = number(row.get("walk"), f"{where}, walk", whole=True)
        people[pid].walks[cond] = {"walk": walk, "collisions": number(row.get("collisions"), f"{where}, collisions",
                                                                       whole=True),
                                   "minutes": number(row.get("minutes"), f"{where}, minutes")}
    for i, row in enumerate(read_sheet(folder / "sus.csv", SUS_COLUMNS), 2):
        pid = row["participant"].strip().upper()
        if pid not in people:
            raise InputError(f"sus.csv line {i}: {pid or 'a blank participant'} is not in participants.csv")
        raw = [row.get(f"q{k}", "") for k in range(1, 11)]
        if not any(raw):
            continue
        if not all(raw):
            warnings.append(f"{pid}: SUS has blank answers, so it is left out")
            continue
        try:
            people[pid].sus = sus_score([int(float(a)) for a in raw])
        except ValueError:
            raise InputError(f"sus.csv line {i}: every answer must be 1, 2, 3, 4 or 5") from None
    return course, people, warnings


# ---------------------------------------------------------------- the report

def _n(v, digits=1) -> str:
    return "-" if v is None or (isinstance(v, float) and math.isnan(v)) else f"{v:.{digits}f}"


def _ci(low, high, digits=1) -> str:
    return "needs 2 participants" if low is None else f"{low:.{digits}f} to {high:.{digits}f}"


def analyse(course: list[dict], people: dict[str, Person], warnings: list[str]) -> dict:
    warnings = list(warnings)
    levels = [r["level"] for r in course]
    if not course:
        warnings.append("course.csv is empty: write the course down (with photos) before the first participant")
    else:
        if "ground" not in levels or "overhead" not in levels:
            warnings.append("the course should mix ground and overhead obstacles (TDR, R13)")
        if any(not r.get("photo") for r in course):
            warnings.append("some obstacles have no photo in course.csv")
    firsts = [p.first for p in people.values() if p.first]
    if abs(firsts.count(CANE) - firsts.count(DEVICE)) > 1:
        warnings.append(f"the order is not balanced: {firsts.count(CANE)} start with the cane alone, "
                        f"{firsts.count(DEVICE)} with the device")
    started = [p for p in people.values() if any(w.get("collisions") is not None for w in p.walks.values())]
    if people and not started:
        warnings.append("nobody has walked yet: fill trials.csv during the test")
    for p in people.values():
        if p.consent is False:
            warnings.append(f"{p.id}: consent is no, so this participant is left out")
        if p not in started:
            continue
        if p.trained is not True:
            warnings.append(f"{p.id}: no cane familiarization session marked (cane_training)")
        w1 = [c for c, w in p.walks.items() if w.get("walk") == 1]
        if p.first and w1 and w1[0] != p.first:
            warnings.append(f"{p.id}: walked {w1[0]} first, but participants.csv says {p.first}")
        if not p.complete:
            warnings.append(f"{p.id}: not finished (collisions missing for one of the two walks)")
    done = [p for p in people.values() if p.complete and p.consent is not False]
    cane = [p.walks[CANE]["collisions"] for p in done]
    device = [p.walks[DEVICE]["collisions"] for p in done]
    diffs = [c - d for c, d in zip(cane, device)]                # more than 0 = fewer collisions with the device
    d_mean, d_low, d_high = mean_ci(diffs)
    better, worse, same, p = sign_test(diffs)
    first_minus_second = []
    for q in done:
        by_walk = {w["walk"]: w["collisions"] for w in q.walks.values()}
        if 1 in by_walk and 2 in by_walk:
            first_minus_second.append(by_walk[1] - by_walk[2])
    o_mean, o_low, o_high = mean_ci(first_minus_second)
    sus = [q.sus for q in people.values() if q.sus is not None and q.consent is not False]
    s_mean, s_low, s_high = mean_ci(sus)

    if len(done) < 2 or math.isnan(d_mean):
        collisions = None
    elif d_low is not None and d_low > 0:
        collisions = True
    elif d_mean > 0:
        collisions = "unsure"
    else:
        collisions = False
    sus_met = None if not sus else s_mean >= SUS_TARGET
    met = collisions is True and sus_met is True
    return {"course": course, "people": people, "done": done, "warnings": warnings,
            "cane": cane, "device": device, "diffs": diffs, "diff": (d_mean, d_low, d_high),
            "sign": (better, worse, same, p), "order": (o_mean, o_low, o_high, len(first_minus_second)),
            "sus": sus, "sus_ci": (s_mean, s_low, s_high), "collisions_met": collisions, "sus_met": sus_met,
            "met": met}


def _verdict_text(v) -> str:
    return {True: "met", False: "not met", None: "not measured yet", "unsure": "fewer, but not sure yet"}[v]


def to_markdown(r: dict) -> str:
    people, done = r["people"], r["done"]
    d_mean, d_low, d_high = r["diff"]
    better, worse, same, p = r["sign"]
    s_mean, s_low, s_high = r["sus_ci"]
    o_mean, o_low, o_high, o_n = r["order"]
    out = ["# User test, R13 (Week 10)", "",
           f"Made on {date.today().isoformat()} with `python -m qa.user_test`. "
           f"{len(done)} of {len(people)} participants finished both walks.", "",
           "| R13 | Target | Result | |", "|---|---|---|---|",
           f"| Collisions | Fewer with the cane + device than with the cane alone | "
           f"{_n(d_mean, 2)} fewer per participant (95% CI {_ci(d_low, d_high, 2)}) | "
           f"**{_verdict_text(r['collisions_met'])}** |",
           f"| Usability | SUS >= {SUS_TARGET:g} | mean {_n(s_mean)} (95% CI {_ci(s_low, s_high)}), "
           f"{len(r['sus'])} answers | **{_verdict_text(r['sus_met'])}** |", "",
           f"Overall: **{'R13 met' if r['met'] else 'R13 not met yet'}**. "
           "Collisions count as met when the whole 95% interval is above 0.", "",
           "## Collisions", "",
           f"Total: {sum(r['cane']):g} with the cane alone, {sum(r['device']):g} with the cane + device. "
           f"{better} participants had fewer with the device, {worse} more, {same} the same "
           f"(sign test, two-sided p = {p:.3f}).", "",
           "![Collisions per participant](collisions.svg)", "",
           "| Participant | Walked first | Cane alone | Cane + device | Fewer with the device |",
           "|---|---|---|---|---|"]
    for q in done:
        c, d = q.walks[CANE]["collisions"], q.walks[DEVICE]["collisions"]
        out.append(f"| {q.id} | {LABEL.get(q.first, '-')} | {c:g} | {d:g} | {c - d:g} |")
    out += ["", "## Order (why half start with each)", "",
            f"First walk minus second walk: {_n(o_mean, 2)} collisions (95% CI {_ci(o_low, o_high, 2)}, "
            f"{o_n} participants). Above 0 means people got better at the course on the second walk: "
            "that is what the balanced order cancels out.", "",
            "## SUS", "",
            "| Participant | SUS (0 - 100) |", "|---|---|"]
    out += [f"| {q.id} | {q.sus:g} |" for q in people.values() if q.sus is not None]
    lv = [c["level"] for c in r["course"]]
    out += ["", "## Course", "",
            f"{len(r['course'])} obstacles: {lv.count('ground')} on the ground, {lv.count('overhead')} overhead. "
            "It must not change after the first participant.", ""]
    if r["warnings"]:
        out += ["## To check", ""] + [f"- {w}" for w in r["warnings"]] + [""]
    out += ["## Done when", "",
            f"- [{'x' if done and len(done) == len(people) else ' '}] every participant walked both ways",
            "- [ ] the progress chart of the 3 route rounds is ready (`python -m qa.progress`)", ""]
    return "\n".join(out)


def to_screen(r: dict) -> str:
    d_mean, d_low, d_high = r["diff"]
    better, worse, same, p = r["sign"]
    s_mean, s_low, s_high = r["sus_ci"]
    lines = [f"User test, R13: {len(r['done'])} of {len(r['people'])} participants finished both walks", "",
             f"  Collisions   cane alone {sum(r['cane']):g}, cane + device {sum(r['device']):g}",
             f"               {_n(d_mean, 2)} fewer per participant, 95% CI {_ci(d_low, d_high, 2)}",
             f"               fewer for {better}, more for {worse}, same for {same} (sign test p = {p:.3f})",
             f"               -> {_verdict_text(r['collisions_met'])}",
             f"  SUS          mean {_n(s_mean)}, 95% CI {_ci(s_low, s_high)}, target {SUS_TARGET:g}"
             f" -> {_verdict_text(r['sus_met'])}", ""]
    for w in r["warnings"]:
        lines.append(f"  check: {w}")
    lines += ["", f"RESULT: {'R13 MET' if r['met'] else 'R13 NOT MET YET'}"]
    return "\n".join(lines)


def report(folder: Path) -> dict:
    course, people, warnings = load(folder)
    r = analyse(course, people, warnings)
    pairs = [(q.id, q.walks[CANE]["collisions"], q.walks[DEVICE]["collisions"]) for q in r["done"]]
    (folder / "collisions.svg").write_text(
        paired_chart("Collisions on the same course", (LABEL[CANE], LABEL[DEVICE]), pairs, "collisions"),
        encoding="utf-8")
    (folder / "report.md").write_text(to_markdown(r) + "\n", encoding="utf-8")
    return r


# ---------------------------------------------------------------- demo

DEMO_COURSE = """obstacle,level,what,distance_m,side,height_cm,size_cm,photo,notes
1,ground,box,4,A,40,50x40,o1.jpg,
2,overhead,hanging board,9,A,160,60x40,o2.jpg,head height
3,ground,chair,14,R,90,45x45,o3.jpg,
4,overhead,open window,19,L,150,80x10,o4.jpg,
5,ground,bin,24,A,70,40x40,o5.jpg,
"""
DEMO_COLLISIONS = {"P01": (3, 1), "P02": (2, 1), "P03": (4, 2), "P04": (2, 2), "P05": (3, 0), "P06": (1, 1),
                   "P07": (4, 1), "P08": (3, 2)}
DEMO_SUS = [[4, 2, 4, 2, 4, 2, 4, 2, 4, 1], [5, 1, 4, 2, 4, 1, 5, 2, 4, 2], [3, 2, 4, 3, 4, 2, 4, 2, 3, 2],
            [4, 2, 4, 1, 4, 2, 4, 3, 4, 2], [5, 2, 5, 2, 4, 1, 4, 1, 5, 1], [3, 3, 3, 3, 3, 2, 4, 2, 3, 3],
            [4, 1, 5, 2, 4, 2, 4, 2, 4, 2], [4, 2, 4, 2, 3, 2, 4, 2, 4, 2]]


def demo(tmp: Path) -> dict:
    folder = tmp / "user_test_demo"
    new_folder(folder, len(DEMO_COLLISIONS), seed=10)
    (folder / "course.csv").write_text(DEMO_COURSE, encoding="utf-8")
    with open(folder / "participants.csv", newline="", encoding="utf-8-sig") as f:
        firsts = {r["participant"]: r["first"] for r in csv.DictReader(f)}
    with open(folder / "participants.csv", "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(PARTICIPANT_COLUMNS)
        w.writerows([[p, first, "yes", "yes", ""] for p, first in firsts.items()])
    with open(folder / "trials.csv", "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(TRIAL_COLUMNS)
        for p, first in firsts.items():
            cane, device = DEMO_COLLISIONS[p]
            second = DEVICE if first == CANE else CANE
            n = {CANE: cane, DEVICE: device}
            w.writerow([p, 1, first, n[first], 6, ""])
            w.writerow([p, 2, second, n[second], 6, ""])
    with open(folder / "sus.csv", "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(SUS_COLUMNS)
        w.writerows([[p] + answers + [""] for p, answers in zip(firsts, DEMO_SUS)])
    return report(folder)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="User test (R13): the cane with the device against the cane alone.")
    ap.add_argument("folder", nargs="?", help="folder with course.csv, participants.csv, trials.csv and sus.csv")
    ap.add_argument("--new", metavar="FOLDER", help="make FOLDER with the 4 sheets")
    ap.add_argument("--participants", type=int, default=10, help="with --new: how many (default 10)")
    ap.add_argument("--seed", type=int, default=2026, help="with --new: the random order's seed (default 2026)")
    ap.add_argument("--demo", action="store_true", help="made-up user test: try it without changing anything")
    args = ap.parse_args(argv)
    try:
        if args.demo:
            with tempfile.TemporaryDirectory() as tmp:
                r = demo(Path(tmp))
                print(to_screen(r))
            print("\nDemo only: made-up data, nothing of yours was changed.")
            return 0 if r["met"] else 1
        if args.new:
            paths = new_folder(Path(args.new), args.participants, args.seed)
            with open(paths[1], newline="", encoding="utf-8-sig") as f:
                firsts = [r["first"] for r in csv.DictReader(f)]
            print(f"Made {len(paths)} sheets in {args.new}: " + ", ".join(p.name for p in paths))
            print(f"{args.participants} participants: {firsts.count(CANE)} start with the cane alone, "
                  f"{firsts.count(DEVICE)} with the device (random order, seed {args.seed}).")
            print("Fill course.csv before the first participant. Then fill the others during the test.")
            return 0
        if not args.folder:
            ap.error("give the folder (or --new FOLDER, or --demo)")
        folder = Path(args.folder)
        r = report(folder)
    except InputError as e:
        print(f"Problem: {e}", file=sys.stderr)
        return 2
    print(to_screen(r))
    print(f"\nSaved {folder / 'report.md'} and collisions.svg")
    return 0 if r["met"] else 1


if __name__ == "__main__":
    sys.exit(main())
