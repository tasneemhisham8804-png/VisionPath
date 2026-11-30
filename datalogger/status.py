"""
Device status history: how the device is doing, saved in the on-device database (table device_status).

The datalogger writes a row at the start of every live session, then every [device_status]
every_s (3600 s for now), and one at the end. The uploader (Abdelrahman) sends the rows to
the server later and fills uploaded_at.

    python -m datalogger.status            # the last rows
    python -m datalogger.status --now      # write a row now (outside a session) and show it

What a row says (empty = not known yet):
    internet        the backend answered ([device_status] backend_host, blank until it is on Azure)
    cpu_temp_c      Pi CPU temperature (/sys/class/thermal)
    throttled       the Pi slowed itself down (vcgencmd get_throttled)
    disk_free_mb    free space where the database is
    camera_ok, ultrasonic_ok, detector_ok   from the health watch: sending, stopped, or not seen yet
    boot_check      result of the last boot health check (data/boot_check.json)
    gps_fix, battery_pct   empty until the GPS and battery message formats are agreed
"""

from __future__ import annotations

import argparse
import json
import shutil
import socket
import sqlite3
import subprocess
import sys
import time
from pathlib import Path

from datalogger.config import REPO_ROOT, datalogger_settings, load_config
from datalogger.db import open_db, utc_now

EVERY_S = 3600.0
BOOT_CHECK_FILE = REPO_ROOT / "data" / "boot_check.json"
COLUMNS = ("internet", "cpu_temp_c", "throttled", "disk_free_mb", "camera_ok", "ultrasonic_ok", "detector_ok",
           "boot_check", "gps_fix", "battery_pct")
WATCHED = ("camera", "ultrasonic", "detector")


def settings(cfg: dict | None) -> dict:
    s = {"every_s": EVERY_S, "backend_host": "", "backend_port": 443}
    s.update((cfg or {}).get("device_status") or {})
    return s


# ---------- each reading returns a value, or None when it cannot be known here ----------

def internet(host: str, port: int, timeout_s: float = 3.0, connect=socket.create_connection):
    if not host:
        return None
    try:
        with connect((host, int(port)), timeout=timeout_s):
            return 1
    except OSError:
        return 0


def cpu_temp_c(path: str = "/sys/class/thermal/thermal_zone0/temp"):
    try:
        return round(int(Path(path).read_text().strip()) / 1000, 1)
    except (OSError, ValueError):
        return None


def parse_throttled(text: str):
    """'throttled=0x50000' -> 1 (it happened), 'throttled=0x0' -> 0."""
    try:
        return 1 if int(text.strip().split("=")[1], 16) else 0
    except (IndexError, ValueError):
        return None


def throttled(run=subprocess.run):
    try:
        out = run(["vcgencmd", "get_throttled"], capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    return parse_throttled(out.stdout) if out.returncode == 0 else None


def disk_free_mb(path) -> float | None:
    try:
        return round(shutil.disk_usage(Path(path)).free / 1e6, 1)
    except OSError:
        return None


def boot_check(path=BOOT_CHECK_FILE):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8")).get("result")
    except (OSError, ValueError, AttributeError):
        return None


def module_states(health) -> dict:
    """From qa.health.Health: 1 = sending, 0 = stopped, None = not seen in this session."""
    out = {}
    for name in WATCHED:
        if health is None or name not in health.last_ns:
            out[f"{name}_ok"] = None
        else:
            out[f"{name}_ok"] = 0 if name in health.down else 1
    return out


class StatusRecorder:
    """Writes device_status rows. Every reading can be replaced by a function, for tests."""

    def __init__(self, conn, session_id, s: dict, db_path, health=None, readings: dict | None = None,
                 clock=time.monotonic, now_ns=time.monotonic_ns):
        self.conn, self.session_id, self.s, self.db_path, self.health = conn, session_id, s, db_path, health
        self.clock, self.now_ns = clock, now_ns
        self.every_s = float(s["every_s"])
        self._last = None
        r = {
            "internet": lambda: internet(s["backend_host"], s["backend_port"]),
            "cpu_temp_c": cpu_temp_c,
            "throttled": throttled,
            "disk_free_mb": lambda: disk_free_mb(Path(self.db_path).parent),
            "boot_check": boot_check,
            "gps_fix": lambda: None,
            "battery_pct": lambda: None,
        }
        r.update(readings or {})
        self.readings = r

    def row(self) -> dict:
        values = {k: fn() for k, fn in self.readings.items()}
        if self.health is not None:
            self.health.tick(self.now_ns())        # notice a module that went quiet since its last message
        values.update(module_states(self.health))
        return {k: values.get(k) for k in COLUMNS}

    def record(self, reason: str) -> dict:
        values = self.row()
        self.conn.execute(
            f"INSERT INTO device_status (session_id, ts, reason, {', '.join(COLUMNS)}) "
            f"VALUES (?, ?, ?, {', '.join('?' * len(COLUMNS))})",
            (self.session_id, utc_now(), reason, *[values[k] for k in COLUMNS]))
        self.conn.commit()
        self._last = self.clock()
        return values

    def tick(self) -> dict | None:
        """Write a row when every_s has passed since the last one."""
        if self._last is None:
            return self.record("start")
        if self.clock() - self._last >= self.every_s:
            return self.record("every")
        return None


def show(conn, limit: int = 10) -> str:
    rows = conn.execute(f"SELECT status_id, ts, reason, {', '.join(COLUMNS)} FROM device_status "
                        "ORDER BY status_id DESC LIMIT ?", (limit,)).fetchall()
    if not rows:
        return "No device status rows yet."
    head = ["#", "time (UTC)", "why", "net", "CPU C", "slow", "free MB", "cam", "ultra", "detect", "boot", "GPS",
            "batt"]
    cells = [[("-" if v is None else str(v)) for v in r] for r in rows]
    cells = [[c[0], c[1][:19], *c[2:]] for c in cells]
    widths = [max(len(x) for x in col) for col in zip(head, *cells)]
    line = lambda r: "  ".join(x.ljust(w) for x, w in zip(r, widths))
    return "\n".join([line(head), line(["-" * w for w in widths])] + [line(c) for c in cells])


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Device status history on the Pi.")
    ap.add_argument("--now", action="store_true", help="write a row now and show it")
    ap.add_argument("--db", help="database (default: [datalogger] db_path)")
    ap.add_argument("--last", type=int, default=10, help="how many rows to show")
    args = ap.parse_args(argv)
    cfg = load_config()
    db = Path(args.db) if args.db else datalogger_settings(cfg)["db_path"]
    conn = open_db(db)
    try:
        if args.now:
            StatusRecorder(conn, None, settings(cfg), db).record("now")
        print(f"Device status history ({db}), newest first. '-' = not known yet\n")
        print(show(conn, args.last))
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
