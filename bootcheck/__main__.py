"""python -m bootcheck [--record]: the boot health check (see bootcheck/check.py)."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from bootcheck.check import FAIL, as_json, demo_results, record_faults, run, verdict
from datalogger.config import REPO_ROOT, ConfigError, datalogger_settings, load_config
from datalogger.db import end_session, open_db, start_session, utc_now

RESULT_FILE = REPO_ROOT / "data" / "boot_check.json"


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Boot health check: camera, AI HAT+, IMU, GPS and ESP32.")
    ap.add_argument("--record", action="store_true", help="save every failure as a fault in the database")
    ap.add_argument("--out", default=str(RESULT_FILE), help="where to save the result (JSON)")
    ap.add_argument("--demo", action="store_true", help="made-up devices that all answer (nothing is saved)")
    args = ap.parse_args(argv)
    try:
        cfg = load_config()
    except ConfigError as e:
        print(f"Config error: {e}")
        return 2

    results = demo_results() if args.demo else run(cfg)
    print("Boot health check" + (" (demo: made-up devices)" if args.demo else "") + "\n")
    width = max(len(r.device) for r in results)
    for r in results:
        print(f"  {r.device:<{width + 2}}{r.status:<17}{r.detail}")
    result = verdict(results)
    print(f"\nRESULT: {result}")
    if args.demo:
        return 0

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(as_json(results), indent=2), encoding="utf-8")
    print(f"Saved: {out}")

    if args.record and any(r.status == FAIL for r in results):
        # The check runs at boot, before the datalogger: its faults get a short session of their own,
        # ended at once, so they never join a session left open by a crash (Week 11 telemetry check).
        dl = datalogger_settings(cfg)
        conn = open_db(dl["db_path"])
        try:
            session = start_session(conn, user_id=int(dl["user_id"]), kind="boot_check")
            n = record_faults(conn, session, results, utc_now())
            end_session(conn, session)
        finally:
            conn.close()
        print(f"Faults saved in the database: {n} (session {session})")
    elif args.record:
        print("Faults saved in the database: 0 (nothing failed)")
    return 1 if result == FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
