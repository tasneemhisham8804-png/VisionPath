"""
Wellbeing check in the field (Week 11): false alarms, and how fast the caregiver hears.

    python -m qa.wellbeing_field --sheet D:\\GRADUATION\\wellbeing_field --db D:\\GRADUATION\\pi_data\\visionpath.db
    (fill truth, arrived, notified_at and acknowledged_at in wellbeing_alarms.csv; Excel opens it)
    python -m qa.wellbeing_field D:\\GRADUATION\\wellbeing_field --db D:\\GRADUATION\\pi_data\\visionpath.db
    python -m qa.wellbeing_field --demo

The sheet has one line per time the caregiver was told (outcome "escalated"). Run --sheet again
after more walks: new lines are added, what you typed is kept.

    truth            real  = the user needed help, or could not answer for a real reason
                     false = the user was fine (a false alarm)            (حقيقي / غلط also work)
    arrived          yes / no: did the caregiver's phone get it? "no" is a silent failure
    notified_at      the time the caregiver's phone rang (HH:MM:SS on that day, or a full date and time)
    acknowledged_at  the time the caregiver tapped "I've seen it"
                     (both are read from the database instead when the uploader has filled them)

The report:
    exposure         hours of use: the device sessions in the database (replays left out)
    checks           how many times the user was asked, and how each one ended
    false alarms     false escalations per 8 h of use, with an exact 95% interval (Poisson).
                     Reference: R6 allows at most 1 false emergency dispatch per 8 h (for falls)
    delivery         seconds from the escalation to the caregiver's phone: R7 asks 30 s or less,
                     with zero silent failures; and seconds until the caregiver acknowledged

Times in the sheet are local (Cairo); the database keeps UTC.
"""

from __future__ import annotations

import argparse
import csv
import sqlite3
import statistics
import sys
import tempfile
from datetime import datetime, time, timedelta, timezone
from pathlib import Path

from datalogger.db import parse_utc_text
from qa import stats
from qa.walk_report import InputError

SHEET = "wellbeing_alarms.csv"
COLUMNS = ["check_id", "session", "asked_at", "told_at", "place", "truth", "arrived", "notified_at",
           "acknowledged_at", "notes"]
TYPED = ("truth", "arrived", "notified_at", "acknowledged_at", "notes")
REAL, FALSE = "real", "false"
TRUTH_WORDS = {REAL: {"real", "true", "r", "yes", "حقيقي", "حقيقى", "صح"},
               FALSE: {"false", "false alarm", "f", "no", "غلط", "كاذب", "كاذبة"}}
YES_NO = {"yes": {"yes", "y", "ok", "نعم", "اه", "ايوه", "وصل"}, "no": {"no", "n", "لا", "موصلش", "ماوصلش"}}
R7_SECONDS = 30.0
R6_PER_8H = 1.0
LOCAL_FMT = "%Y-%m-%d %H:%M:%S"


def local_tz():
    """Cairo time. On Windows without the tzdata package, UTC+2 (Egypt's winter time)."""
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo("Africa/Cairo")
    except Exception:                                 # noqa: BLE001  (no time zone data on this computer)
        return timezone(timedelta(hours=2))


TZ = local_tz()


def to_local(utc_text: str | None) -> str:
    return "" if not utc_text else parse_utc_text(utc_text).astimezone(TZ).strftime(LOCAL_FMT)


def parse_time(text: str, day_of: datetime, what: str) -> datetime | None:
    """'14:03:22', '14:03' (on the day of day_of, after it) or '2026-12-06 14:03:22'."""
    t = (text or "").strip()
    if not t:
        return None
    try:
        if len(t) <= 8:
            parts = [int(x) for x in t.split(":")]
            clock = time(*parts)
            dt = datetime.combine(day_of.date(), clock, tzinfo=day_of.tzinfo)
            return dt + timedelta(days=1) if dt < day_of - timedelta(hours=1) else dt
        dt = datetime.fromisoformat(t.replace("Z", "+00:00"))
        return dt if dt.tzinfo else dt.replace(tzinfo=day_of.tzinfo)
    except (ValueError, TypeError):
        raise InputError(f"{what}: {text!r} is not a time (write it like 14:03:22)") from None


def one_of(text: str, words: dict, what: str) -> str | None:
    t = (text or "").strip().lower()
    if not t:
        return None
    for key, options in words.items():
        if t in options:
            return key
    raise InputError(f"{what}: {text!r} should be {' or '.join(words)}")


# ---------------------------------------------------------------- the database

def session_hours(conn) -> tuple[float, int]:
    """Hours of use and how many sessions: every session except replays (and boot-check-only sessions)."""
    hours, n = 0.0, 0
    for s in conn.execute("SELECT session_id, started_at, ended_at FROM sessions"):
        sid = s["session_id"]
        kinds = {k for (k,) in conn.execute("SELECT DISTINCT source FROM performance_metrics WHERE session_id = ?",
                                            (sid,)) if k}
        if kinds and kinds <= {"replay"}:
            continue
        first, last = conn.execute("SELECT MIN(ts), MAX(ts) FROM performance_metrics WHERE session_id = ?",
                                   (sid,)).fetchone()
        span = (parse_utc_text(last) - parse_utc_text(first)).total_seconds() if first and last else 0.0
        if s["started_at"] and s["ended_at"]:
            span = max(span, (parse_utc_text(s["ended_at"]) - parse_utc_text(s["started_at"])).total_seconds())
        if span > 0:
            hours += span / 3600
            n += 1
    return hours, n


def checks(conn) -> list[sqlite3.Row]:
    return conn.execute(
        """SELECT w.check_id, w.session_id, w.started_at, w.outcome, w.lat, w.lon, w.ended_at,
                  e.ts AS told_utc, e.caregiver_notified_at, e.acknowledged_at
           FROM wellbeing_checks AS w LEFT JOIN emergency_events AS e ON e.event_id = w.emergency_event_id
           ORDER BY w.started_at""").fetchall()


def open_ro(db: Path):
    conn = sqlite3.connect(Path(db).resolve().as_uri() + "?mode=ro", uri=True)
    conn.row_factory = sqlite3.Row
    return conn


# ---------------------------------------------------------------- the sheet

def read_sheet(path: Path) -> dict:
    if not path.is_file():
        return {}
    with path.open(encoding="utf-8-sig", newline="") as f:
        return {(r.get("check_id") or "").strip(): r for r in csv.DictReader(f) if (r.get("check_id") or "").strip()}


def write_sheet(folder: Path, rows: list[sqlite3.Row]) -> tuple[Path, int, int]:
    """One line per escalation. Keeps what was typed; adds the new ones. Returns (path, lines, new)."""
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / SHEET
    old = read_sheet(path)
    out, new = [], 0
    for r in rows:
        if r["outcome"] != "escalated":
            continue
        key = str(r["check_id"])
        line = {"check_id": key, "session": r["session_id"], "asked_at": to_local(r["started_at"]),
                "told_at": to_local(r["told_utc"] or r["ended_at"]),
                "place": "" if r["lat"] is None else f"{r['lat']:.5f}, {r['lon']:.5f}"}
        prev = old.get(key)
        if prev is None:
            new += 1
            prev = {}
        for k in TYPED:
            line[k] = prev.get(k, "") or ""
        if not line["notified_at"] and r["caregiver_notified_at"]:
            line["notified_at"] = to_local(r["caregiver_notified_at"])
        if not line["acknowledged_at"] and r["acknowledged_at"]:
            line["acknowledged_at"] = to_local(r["acknowledged_at"])
        out.append(line)
    with path.open("w", encoding="utf-8-sig", newline="") as f:     # utf-8-sig: Excel shows Arabic notes
        w = csv.DictWriter(f, fieldnames=COLUMNS)
        w.writeheader()
        w.writerows(out)
    return path, len(out), new


# ---------------------------------------------------------------- the report

def analyse(conn, sheet: dict) -> dict:
    rows = checks(conn)
    hours, n_sessions = session_hours(conn)
    outcomes: dict[str, int] = {}
    for r in rows:
        outcomes[r["outcome"] or "unfinished"] = outcomes.get(r["outcome"] or "unfinished", 0) + 1
    warnings, alarms = [], []
    for r in rows:
        if r["outcome"] != "escalated":
            continue
        key = str(r["check_id"])
        line = sheet.get(key, {})
        told = parse_utc_text(r["told_utc"] or r["ended_at"]).astimezone(TZ)
        where = f"{SHEET}, check {key}"
        truth = one_of(line.get("truth"), TRUTH_WORDS, f"{where}, truth")
        arrived = one_of(line.get("arrived"), YES_NO, f"{where}, arrived")
        notified = (parse_utc_text(r["caregiver_notified_at"]).astimezone(TZ) if r["caregiver_notified_at"]
                    else parse_time(line.get("notified_at"), told, f"{where}, notified_at"))
        acked = (parse_utc_text(r["acknowledged_at"]).astimezone(TZ) if r["acknowledged_at"]
                 else parse_time(line.get("acknowledged_at"), told, f"{where}, acknowledged_at"))
        if notified is not None and arrived is None:
            arrived = "yes"
        to_phone = None if notified is None else (notified - told).total_seconds()
        to_ack = None if acked is None else (acked - told).total_seconds()
        if to_phone is not None and to_phone < 0:
            warnings.append(f"check {key}: notified_at is before the escalation; check the time")
            to_phone = None
        if to_ack is not None and to_ack < 0:
            warnings.append(f"check {key}: acknowledged_at is before the escalation; check the time")
            to_ack = None
        if truth is None:
            warnings.append(f"check {key}: truth is empty (real or false?)")
        alarms.append({"check": key, "told": told, "truth": truth, "arrived": arrived,
                       "to_phone_s": to_phone, "to_ack_s": to_ack})
    false = sum(a["truth"] == FALSE for a in alarms)
    real = sum(a["truth"] == REAL for a in alarms)
    rate8 = stats.rate(false, hours, 8.0)
    phone = [a["to_phone_s"] for a in alarms if a["to_phone_s"] is not None]
    ack = [a["to_ack_s"] for a in alarms if a["to_ack_s"] is not None]
    silent = sum(a["arrived"] == "no" for a in alarms)
    return {"hours": hours, "sessions": n_sessions, "checks": len(rows), "outcomes": outcomes,
            "escalations": len(alarms), "real": real, "false": false, "unmarked": len(alarms) - real - false,
            "rate8": rate8, "phone": phone, "ack": ack, "silent": silent, "alarms": alarms, "warnings": warnings}


def _f(v, digits=1) -> str:
    return "-" if v is None else f"{v:.{digits}f}"


def lines(r: dict) -> list[str]:
    out = [f"Exposure        {r['hours']:.1f} h of use in {r['sessions']} session(s)",
           f"Checks          {r['checks']} questions: " + (", ".join(f"{k} {v}" for k, v in sorted(r["outcomes"].items()))
                                                          or "none yet"),
           f"Caregiver told  {r['escalations']}: {r['real']} real, {r['false']} false, {r['unmarked']} not marked yet"]
    v, lo, hi = r["rate8"]
    if v is None:
        out.append("False alarms    no hours of use yet")
    elif r["unmarked"]:
        out.append(f"False alarms    not counted yet: mark the {r['unmarked']} escalation(s) real or false first")
    else:
        verdict = "within" if v <= R6_PER_8H else "above"
        out.append(f"False alarms    {v:.2f} per 8 h, 95% CI {lo:.2f} to {hi:.2f} ({verdict} the R6 reference of "
                   f"{R6_PER_8H:g} per 8 h)")
    if r["phone"]:
        within = sum(s <= R7_SECONDS for s in r["phone"])
        out.append(f"To the phone    median {statistics.median(r['phone']):.0f} s, slowest {max(r['phone']):.0f} s; "
                   f"{within} of {len(r['phone'])} within {R7_SECONDS:g} s (R7)")
    else:
        out.append("To the phone    no times yet (notified_at)")
    out.append(f"Silent failures {r['silent']} (arrived = no; R7 wants 0)")
    if r["ack"]:
        out.append(f"Acknowledged    median {statistics.median(r['ack']):.0f} s, slowest {max(r['ack']):.0f} s "
                   "after the escalation")
    return out


def verdict(r: dict) -> str:
    if r["rate8"][0] is None:
        return "no data yet"
    if r["unmarked"]:
        return f"mark the {r['unmarked']} escalation(s) real or false in {SHEET} first"
    parts = []
    parts.append("delivery within 30 s" if r["phone"] and max(r["phone"]) <= R7_SECONDS and not r["silent"]
                 else "delivery: check the slow or missing ones" if r["phone"] or r["silent"] else "delivery: no times yet")
    parts.append("false alarms within the reference" if r["rate8"][0] <= R6_PER_8H
                 else "false alarms above the reference")
    return "; ".join(parts)


def to_markdown(r: dict, db) -> str:
    out = ["# Wellbeing check in the field", "", f"Database: `{db}`. Made by `python -m qa.wellbeing_field`.", "",
           "```", *lines(r), "```", "", f"**Result:** {verdict(r)}", "",
           "| Check | Told at (Cairo) | Truth | Arrived | To the phone (s) | Acknowledged (s) |",
           "|---|---|---|---|---|---|"]
    for a in r["alarms"]:
        out.append(f"| {a['check']} | {a['told'].strftime(LOCAL_FMT)} | {a['truth'] or '-'} | {a['arrived'] or '-'} | "
                   f"{_f(a['to_phone_s'], 0)} | {_f(a['to_ack_s'], 0)} |")
    if r["warnings"]:
        out += ["", "Warnings:", *[f"- {w}" for w in r["warnings"]]]
    return "\n".join(out) + "\n"


# ---------------------------------------------------------------- demo

def demo(folder: Path) -> tuple[Path, Path]:
    """8 hours of made-up use: 12 questions, 3 escalations (1 real, 2 false), times typed in the sheet."""
    from datalogger.db import open_db, to_utc_text
    db = folder / "demo.db"
    conn = open_db(db)
    base = datetime(2026, 12, 7, 7, 0, tzinfo=timezone.utc)
    for day in range(2):                                     # two 4-hour days
        start = base + timedelta(days=day)
        sid = conn.execute("INSERT INTO sessions (user_id, started_at, ended_at) VALUES (1, ?, ?)",
                           (to_utc_text(start), to_utc_text(start + timedelta(hours=4)))).lastrowid
        for i in range(6):
            asked = start + timedelta(minutes=30 + 35 * i)
            told = asked + timedelta(seconds=75)
            escalated = (day, i) in {(0, 2), (1, 1), (1, 4)}
            event = None
            if escalated:
                event = conn.execute("INSERT INTO emergency_events (event_uid, user_id, session_id, ts, trigger_type) "
                                     "VALUES (?, 1, ?, ?, 'wellbeing')",
                                     (f"wb-demo-{day}-{i}", sid, to_utc_text(told))).lastrowid
            conn.execute("INSERT INTO wellbeing_checks (user_id, session_id, interval_min, started_at, lat, lon, "
                         "attempts, outcome, emergency_event_id, notification_status, ended_at) "
                         "VALUES (1, ?, 15, ?, 30.0444, 31.2357, ?, ?, ?, ?, ?)",
                         (sid, to_utc_text(asked), 2 if escalated else 1,
                          "escalated" if escalated else ("okay_voice" if i % 2 else "okay_button"),
                          event, "queued" if escalated else "not_needed",
                          to_utc_text(told if escalated else asked + timedelta(seconds=9))))
    conn.commit()
    rows = checks(conn)
    conn.close()
    sheet_dir = folder / "sheet"
    path, _, _ = write_sheet(sheet_dir, rows)
    typed = [("false", "yes", 12, 60, "was sitting at a cafe, did not hear the question"),
             ("real", "yes", 18, 95, "volunteer asked to stay still on purpose"),
             ("false", "yes", 41, 140, "phone in a pocket on silent")]
    with path.open(encoding="utf-8-sig", newline="") as f:
        sheet = list(csv.DictReader(f))
    for line, (truth, arrived, s_phone, s_ack, note) in zip(sheet, typed):
        told = datetime.strptime(line["told_at"], LOCAL_FMT)
        line.update(truth=truth, arrived=arrived, notes=note,
                    notified_at=(told + timedelta(seconds=s_phone)).strftime("%H:%M:%S"),
                    acknowledged_at=(told + timedelta(seconds=s_ack)).strftime("%H:%M:%S"))
    with path.open("w", encoding="utf-8-sig", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLUMNS)
        w.writeheader()
        w.writerows(sheet)
    return db, sheet_dir


def report(folder: Path, db: Path) -> dict:
    conn = open_ro(db)
    try:
        return analyse(conn, read_sheet(Path(folder) / SHEET))
    finally:
        conn.close()


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Wellbeing check in the field: false alarms and delivery times.")
    ap.add_argument("folder", nargs="?", help="the folder with wellbeing_alarms.csv")
    ap.add_argument("--db", help="the database copied from the Pi")
    ap.add_argument("--sheet", metavar="FOLDER", help="make or complete wellbeing_alarms.csv in FOLDER")
    ap.add_argument("--demo", action="store_true", help="made-up data: try it without changing anything")
    args = ap.parse_args(argv)
    try:
        if args.demo:
            with tempfile.TemporaryDirectory() as tmp:
                db, folder = demo(Path(tmp))
                r = report(folder, db)
                print("Wellbeing check in the field (demo: made-up data)\n")
                print("\n".join("  " + l for l in lines(r)))
                print(f"\nRESULT: {verdict(r)}\n\nDemo only: made-up data, nothing of yours was changed.")
            return 0
        if not args.db or not Path(args.db).is_file():
            ap.error("give --db with the database copied from the Pi")
        if args.sheet:
            conn = open_ro(Path(args.db))
            try:
                path, n, new = write_sheet(Path(args.sheet), checks(conn))
            finally:
                conn.close()
            print(f"{path}: {n} escalation(s), {new} new. Fill truth, arrived, notified_at and acknowledged_at.")
            return 0
        if not args.folder:
            ap.error("give the folder with wellbeing_alarms.csv (make it with --sheet FOLDER)")
        r = report(Path(args.folder), Path(args.db))
    except InputError as e:
        print(f"Problem in the sheet: {e}", file=sys.stderr)
        return 2
    print("Wellbeing check in the field\n")
    print("\n".join("  " + l for l in lines(r)))
    for w in r["warnings"]:
        print(f"Warning: {w}")
    out = Path(args.folder) / "report.md"
    out.write_text(to_markdown(r, args.db), encoding="utf-8")
    print(f"\nRESULT: {verdict(r)}\nSaved {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
