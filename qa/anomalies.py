"""
Telemetry check (Week 11): look through the device database for anything unusual.

    python -m qa.anomalies --db D:\\GRADUATION\\pi_data\\visionpath.db              # every session
    python -m qa.anomalies --db D:\\GRADUATION\\pi_data\\visionpath.db --session 12
    python -m qa.anomalies --db D:\\GRADUATION\\pi_data\\visionpath.db --recordings D:\\GRADUATION\\pi_data\\blackbox
    python -m qa.anomalies --demo                                                # a made-up session with problems

Copy the database from the Pi first (Pi guide, step 7), with the datalogger stopped. The check
only reads it. Findings are high (look at it before the next walk), medium (look at it this
week) or info (good to know):

    Sessions       a session that never ended: the Pi lost power or the datalogger crashed   high
    Silences       database: the detector results (one per camera frame) stopped for more than
                   1 s, so the camera or the detector went quiet                             medium; over 5 s high
                   --recordings FOLDER (black box files, qa.record files): the camera, the
                   ultrasonic sensor or the detector quiet longer than the degraded modes
                   table allows (0.5 s, 0.5 s, 1 s), found by the health watch               medium; over 5 s high
    Speed          a stage with p95 over the target ([targets] latency_p95_ms, 300 ms)       high
                   single messages slower than 1 s                                           medium
    Faults         a fault that never recovered                                              medium
                   3 faults or more within one minute                                        medium
    Device status  throttled, or CPU at 80 C or more                                         high
                   a module stopped (not counted in the "end" row: the modules stop
                   before the datalogger), or the boot check said FAIL                       high
                   less than 500 MB free, no internet 3 rows in a row, battery 15% or less,
                   battery down by 20 points or more within an hour                          medium
    Black box      more than 3 near misses per 10 minutes (are they real, or false alerts?)  medium
    Wellbeing      the caregiver was told: check it in the wellbeing field report            info
    Clock          a session over 12 hours, or messages timed before their session started   medium

Writes anomalies.md next to the database (or --out FILE). Exit code: 1 if anything is high, else 0.
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import sys
import tempfile
from dataclasses import dataclass
from datetime import timedelta
from pathlib import Path

from datalogger.config import ConfigError, latency_target_ms, load_config
from datalogger.db import parse_utc_text
from datalogger.report import latency_stats
from qa import health

HIGH, MEDIUM, INFO = "high", "medium", "info"
LEVELS = (HIGH, MEDIUM, INFO)

SLOW_MESSAGE_MS = 1000
LONG_SILENCE_S = 5.0
FAULT_BURST = 3                      # this many faults ...
FAULT_BURST_S = 60                   # ... within this many seconds
HOT_C = 80.0
LOW_DISK_MB = 500.0
OFFLINE_ROWS = 3
LOW_BATTERY = 15
BATTERY_DROP = 20                    # points ...
BATTERY_DROP_S = 3600                # ... within an hour
NEAR_MISS_PER_10MIN = 3.0
LONG_SESSION_H = 12.0
# Raw sensor readings get no latency row in the database (their latency is 0 by definition), so the
# database shows a silence through the detector results: one per camera frame. Recordings show all three.
SILENCE_LIMIT_S = {"detection_set": health.MODULE_TIMEOUT_S}


@dataclass
class Finding:
    level: str
    session: int | None
    what: str
    detail: str


def _t(text):
    return parse_utc_text(text) if text else None


def _kind(conn, sid) -> str:
    kinds = [k for (k,) in conn.execute("SELECT DISTINCT source FROM performance_metrics WHERE session_id = ?",
                                        (sid,)) if k]
    return ", ".join(sorted(kinds)) or "no messages"


def _boot_only(conn, sid) -> bool:
    """A short session the boot check made for its faults (python -m bootcheck --record)."""
    n_msgs = conn.execute("SELECT COUNT(*) FROM performance_metrics WHERE session_id = ?", (sid,)).fetchone()[0]
    other = conn.execute("SELECT COUNT(*) FROM faults WHERE session_id = ? AND detected_by != 'self_test'",
                         (sid,)).fetchone()[0]
    boot = conn.execute("SELECT COUNT(*) FROM faults WHERE session_id = ? AND detected_by = 'self_test'",
                        (sid,)).fetchone()[0]
    return n_msgs == 0 and other == 0 and boot > 0


# ---------------------------------------------------------------- the checks

def check_session(conn, s, target_ms: float | None) -> list[Finding]:
    sid = s["session_id"]
    out = []
    started, ended = _t(s["started_at"]), _t(s["ended_at"])
    if _boot_only(conn, sid):
        n = conn.execute("SELECT COUNT(*) FROM faults WHERE session_id = ?", (sid,)).fetchone()[0]
        return [Finding(HIGH, sid, "Boot check failed",
                        f"{n} device(s) failed the boot check at {s['started_at'][:19]}: see the faults table")]
    if ended is None:
        out.append(Finding(HIGH, sid, "Session never ended",
                           f"started {s['started_at'][:19]} and has no end: the Pi lost power or the datalogger "
                           "crashed (or it is still running)"))
    elif (ended - started) > timedelta(hours=LONG_SESSION_H):
        out.append(Finding(MEDIUM, sid, "Very long session",
                           f"{(ended - started).total_seconds() / 3600:.1f} h: was the clock right?"))

    # speed
    stats = latency_stats(conn, sid)
    if target_ms is not None:
        for st in stats:
            if st["p95"] > target_ms:
                out.append(Finding(HIGH, sid, "Slow stage",
                                   f"{st['stage']}: p95 {st['p95']:.0f} ms, over the {target_ms:g} ms target "
                                   f"({st['n']} messages)"))
    slow = conn.execute("SELECT stage, COUNT(*), MAX(value) FROM performance_metrics WHERE session_id = ? "
                        "AND metric = 'latency_ms' AND value > ? GROUP BY stage ORDER BY stage",
                        (sid, SLOW_MESSAGE_MS)).fetchall()
    for stage, n, worst in slow:
        out.append(Finding(MEDIUM, sid, "Slow messages",
                           f"{stage}: {n} message(s) over {SLOW_MESSAGE_MS} ms, the slowest {worst:.0f} ms"))

    # silences, and messages timed before the session started
    first_ts = None
    for stage, limit in SILENCE_LIMIT_S.items():
        times = [_t(ts) for (ts,) in conn.execute(
            "SELECT ts FROM performance_metrics WHERE session_id = ? AND metric = 'latency_ms' AND stage = ? "
            "ORDER BY ts", (sid, stage))]
        if not times:
            continue
        first_ts = times[0] if first_ts is None else min(first_ts, times[0])
        gaps = [(b - a).total_seconds() for a, b in zip(times, times[1:])]
        long = [g for g in gaps if g > limit]
        if long:
            worst = max(long)
            out.append(Finding(HIGH if worst > LONG_SILENCE_S else MEDIUM, sid, "Camera or detector went quiet",
                               f"no detector results {len(long)} time(s) for over {limit:g} s, the longest "
                               f"{worst:.1f} s"))
    if first_ts is not None and started is not None and first_ts < started - timedelta(seconds=1):
        out.append(Finding(MEDIUM, sid, "Clock",
                           f"messages timed {(started - first_ts).total_seconds():.0f} s before the session started"))

    # faults
    faults = conn.execute("SELECT module, fault_type, detected_at, recovered_at FROM faults WHERE session_id = ? "
                          "ORDER BY detected_at", (sid,)).fetchall()
    open_faults = [f for f in faults if f["recovered_at"] is None]
    if open_faults:
        names = ", ".join(sorted({f"{f['module']} ({f['fault_type']})" for f in open_faults}))
        out.append(Finding(MEDIUM, sid, "Faults never recovered", f"{len(open_faults)}: {names}"))
    times = [_t(f["detected_at"]) for f in faults]
    for i in range(len(times) - FAULT_BURST + 1):
        if (times[i + FAULT_BURST - 1] - times[i]).total_seconds() <= FAULT_BURST_S:
            out.append(Finding(MEDIUM, sid, "Many faults at once",
                               f"{FAULT_BURST} or more faults within {FAULT_BURST_S} s, from "
                               f"{faults[i]['detected_at'][:19]}"))
            break

    # black box
    near = conn.execute("SELECT COUNT(*) FROM blackbox_snapshots WHERE session_id = ? AND trigger_type = 'near_miss'",
                        (sid,)).fetchone()[0]
    if near:
        first, last = conn.execute("SELECT MIN(ts), MAX(ts) FROM performance_metrics WHERE session_id = ?",
                                   (sid,)).fetchone()
        span = (_t(last) - _t(first)).total_seconds() if first and last else 0.0
        if started is not None and ended is not None:
            span = max(span, (ended - started).total_seconds())
        minutes = span / 60
        if minutes and near / minutes * 10 > NEAR_MISS_PER_10MIN:
            out.append(Finding(MEDIUM, sid, "Many near misses",
                               f"{near} in {minutes:.0f} min ({near / minutes * 10:.1f} per 10 min): real, or false "
                               "alerts? Check them in Rerun"))

    # wellbeing
    told = conn.execute("SELECT COUNT(*) FROM wellbeing_checks WHERE session_id = ? AND outcome = 'escalated'",
                        (sid,)).fetchone()[0]
    if told:
        out.append(Finding(INFO, sid, "Caregiver told (wellbeing)",
                           f"{told} time(s): mark each one real or false in the wellbeing field report"))
    return out


def check_status(rows) -> list[Finding]:
    """Device status rows, oldest first (any sessions)."""
    out, offline = [], 0
    seen = set()

    def once(level, sid, what, detail):
        if (sid, what) not in seen:
            seen.add((sid, what))
            out.append(Finding(level, sid, what, detail))

    for r in rows:
        sid, at = r["session_id"], r["ts"][:19]
        if r["throttled"] == 1:
            once(HIGH, sid, "Pi throttled", f"at {at} (CPU {r['cpu_temp_c']} C): heat or low voltage")
        if r["cpu_temp_c"] is not None and r["cpu_temp_c"] >= HOT_C:
            once(HIGH, sid, "Pi too hot", f"{r['cpu_temp_c']} C at {at}")
        # The "end" row is written when the datalogger stops, and the other modules are stopped before it
        # (Pi guide, step 6), so "stopped" there is normal: only the start, hourly and --now rows count.
        for m in ("camera", "ultrasonic", "detector"):
            if r[f"{m}_ok"] == 0 and r["reason"] != "end":
                once(HIGH, sid, f"{m.capitalize()} stopped", f"device status at {at} says it stopped sending")
        if (r["boot_check"] or "").startswith("FAIL"):
            once(HIGH, sid, "Boot check FAIL", f"the last boot check, as seen at {at}")
        if r["disk_free_mb"] is not None and r["disk_free_mb"] < LOW_DISK_MB:
            once(MEDIUM, sid, "Disk almost full", f"{r['disk_free_mb']:.0f} MB free at {at}")
        if r["battery_pct"] is not None and r["battery_pct"] <= LOW_BATTERY:
            once(MEDIUM, sid, "Battery low", f"{r['battery_pct']}% at {at}")
        offline = offline + 1 if r["internet"] == 0 else 0
        if offline == OFFLINE_ROWS:
            once(MEDIUM, sid, "No internet", f"{OFFLINE_ROWS} status rows in a row without the backend, until {at}")
    with_batt = [r for r in rows if r["battery_pct"] is not None]
    for j, b in enumerate(with_batt):                    # compare with every reading of the hour before
        for a in with_batt[:j]:
            dt = (_t(b["ts"]) - _t(a["ts"])).total_seconds()
            if 0 < dt <= BATTERY_DROP_S and a["battery_pct"] - b["battery_pct"] >= BATTERY_DROP:
                once(MEDIUM, b["session_id"], "Battery dropping fast",
                     f"{a['battery_pct']}% to {b['battery_pct']}% in {dt / 60:.0f} min, until {b['ts'][:19]}")
                break
    return out


def check_recordings(folder: Path) -> list[Finding]:
    """Silences in recordings (.jsonl: black box files, qa.record files), found by the health watch."""
    out = []
    for path in sorted(Path(folder).rglob("*.jsonl")):
        lines = [l for l in path.read_text(encoding="utf-8", errors="replace").splitlines() if l.strip()]
        if not lines:
            continue
        events = health.watch(lines)
        end_s = None
        for e in events:
            if e.what != "down":
                continue
            back = next((b for b in events if b.name == e.name and b.what == "back" and b.t_s > e.t_s), None)
            if back is None and end_s is None:
                ts = []
                for line in lines:
                    try:
                        ts.append(int(json.loads(line)["t_mono_ns"]))
                    except (ValueError, KeyError, TypeError):
                        pass
                end_s = (max(ts) - min(ts)) / 1e9 if ts else e.t_s
            quiet = (back.t_s if back else end_s) - e.t_s
            why = f" ({e.reason})" if e.reason else ""
            until = f"back after {quiet:.1f} s" if back else f"still quiet at the end, {quiet:.1f} s"
            out.append(Finding(HIGH if quiet > LONG_SILENCE_S else MEDIUM, None, f"{e.name.capitalize()} went quiet",
                               f"{path.name}: at {e.t_s:.1f} s{why}, {until}"))
    return out


def scan(conn, session: int | None, target_ms: float | None,
         recordings: Path | None = None) -> tuple[list[Finding], list[dict]]:
    q = "SELECT * FROM sessions" + (" WHERE session_id = ?" if session else "") + " ORDER BY session_id"
    sessions = conn.execute(q, (session,) if session else ()).fetchall()
    findings, summary = [], []
    for s in sessions:
        f = check_session(conn, s, target_ms)
        findings += f
        summary.append({"session": s["session_id"], "started": s["started_at"][:19], "kind": _kind(conn, s["session_id"]),
                        **{lv: sum(x.level == lv for x in f) for lv in LEVELS}})
    q = "SELECT * FROM device_status" + (" WHERE session_id = ?" if session else "") + " ORDER BY ts"
    status = check_status(conn.execute(q, (session,) if session else ()).fetchall())
    findings += status
    if recordings is not None:
        findings += check_recordings(recordings)
    for row in summary:
        for x in status:
            if x.session == row["session"]:
                row[x.level] += 1
    order = {lv: i for i, lv in enumerate(LEVELS)}
    findings.sort(key=lambda x: (order[x.level], x.session or 0))
    return findings, summary


# ---------------------------------------------------------------- output

def to_screen(findings, summary, db) -> str:
    lines = [f"Telemetry check: {db}", ""]
    if not summary:
        return "\n".join(lines + ["No sessions in this database."])
    lines.append(f"  {'Session':<9}{'Started (UTC)':<21}{'Kind':<14}{'High':<6}{'Medium':<8}Info")
    for r in summary:
        lines.append(f"  {r['session']:<9}{r['started']:<21}{r['kind'][:13]:<14}{r[HIGH]:<6}{r[MEDIUM]:<8}{r[INFO]}")
    lines.append("")
    if not findings:
        lines.append("Nothing unusual found.")
    for lv in LEVELS:
        these = [f for f in findings if f.level == lv]
        if these:
            lines.append(f"{lv.upper()}")
            for f in these:
                where = f"session {f.session}" if f.session else "recording or no session"
                lines.append(f"  [{where}] {f.what}: {f.detail}")
            lines.append("")
    return "\n".join(lines).rstrip()


def to_markdown(findings, summary, db) -> str:
    out = ["# Telemetry check", "", f"Database: `{db}`. Made by `python -m qa.anomalies`.", "",
           "| Session | Started (UTC) | Kind | High | Medium | Info |", "|---|---|---|---|---|---|"]
    out += [f"| {r['session']} | {r['started']} | {r['kind']} | {r[HIGH]} | {r[MEDIUM]} | {r[INFO]} |" for r in summary]
    out += ["", "| Level | Session | What | Detail |", "|---|---|---|---|"]
    out += [f"| {f.level} | {f.session or '-'} | {f.what} | {f.detail.replace('|', '/')} |" for f in findings]
    if not findings:
        out.append("| - | - | Nothing unusual found | |")
    return "\n".join(out) + "\n"


# ---------------------------------------------------------------- demo

def demo_db(folder: Path) -> Path:
    """A made-up live session with a 6 s camera silence, a slow output stage, a fault left open,
    an unfinished session and a hot, throttled Pi."""
    from datalogger.config import datalogger_settings
    from datalogger.db import open_db, start_session
    from datalogger.run import Service
    from datalogger.status import StatusRecorder, settings as status_settings
    from qa import faults

    s = dict(datalogger_settings(load_config()))
    s["db_path"], s["blackbox_dir"] = folder / "demo.db", folder / "bb"
    lines = faults.camera_down(faults.stub(fault_at_s=50), 20, 26)
    lines = faults.delay_stage(lines, "output_command", 500)
    service = Service(s, source_kind="live", monotonic_start_ns=faults.START_NS)
    for line in lines:
        service.handle(line)
    hot = {"throttled": lambda: 1, "cpu_temp_c": lambda: 83.5, "internet": lambda: 1, "boot_check": lambda: "PASS",
           "disk_free_mb": lambda: 9000.0}
    StatusRecorder(service.conn, service.session_id, status_settings(None), s["db_path"], readings=hot).record("every")
    service.close()
    conn = open_db(s["db_path"])
    start_session(conn, user_id=1)                   # a session that never ends (power cut)
    conn.close()
    return s["db_path"]


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Look through the device database for anything unusual.")
    ap.add_argument("--db", help="the database copied from the Pi")
    ap.add_argument("--session", type=int, help="only this session")
    ap.add_argument("--recordings", help="also look for silences in the .jsonl files of this folder (black box)")
    ap.add_argument("--out", help="where to write the report (default: anomalies.md next to the database)")
    ap.add_argument("--demo", action="store_true", help="a made-up database with problems in it")
    args = ap.parse_args(argv)
    try:
        target = latency_target_ms(load_config())
    except ConfigError as e:
        print(f"Config error: {e}", file=sys.stderr)
        return 2

    tmp = None
    if args.demo:
        tmp = tempfile.TemporaryDirectory()
        db = demo_db(Path(tmp.name))
    elif args.db:
        db = Path(args.db)
        if not db.is_file():
            print(f"No database at {db}. Copy it from the Pi first (Pi guide, step 7).", file=sys.stderr)
            return 2
    else:
        ap.error("give --db FILE (or --demo)")
    try:
        conn = sqlite3.connect(Path(db).resolve().as_uri() + "?mode=ro", uri=True)
        conn.row_factory = sqlite3.Row
        try:
            rec = Path(args.recordings) if args.recordings else (Path(tmp.name) / "bb" if args.demo else None)
            findings, summary = scan(conn, args.session, target, rec)
        finally:
            conn.close()
        print(to_screen(findings, summary, db if not args.demo else "demo database (made-up)"))
        if not args.demo:
            out = Path(args.out) if args.out else Path(db).with_name("anomalies.md")
            out.write_text(to_markdown(findings, summary, db), encoding="utf-8")
            print(f"\nSaved {out}")
        else:
            print("\nDemo only: a made-up database, nothing of yours was read or changed.")
    finally:
        if tmp:
            tmp.cleanup()
    high = sum(f.level == HIGH for f in findings)
    print(f"RESULT: {'look at the ' + str(high) + ' high finding(s) first' if high else 'nothing high'}")
    return 1 if high else 0


if __name__ == "__main__":
    sys.exit(main())
