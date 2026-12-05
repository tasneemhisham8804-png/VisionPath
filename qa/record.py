"""
Record the bus to a file (Week 9): every message, one JSON line each, for a replay later.

    python -m qa.record qa/hard_scenes/C1_dark.jsonl                 # until Ctrl+C
    python -m qa.record qa/hard_scenes/C1_dark.jsonl --duration 60   # stop by itself after 60 s

Run it on the Pi, next to the bus and the other modules. Start a stopwatch on the phone
at the same moment: the seconds on the stopwatch are the seconds of the recording, which is
what qa/hard_scenes/labels.csv asks for. The file works everywhere a recording does:
python -m qa.matrix (hard scenes), python -m datalogger.run --from-file, the Rerun viewer,
and qa/benchmarks/ for the regression gate.
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

from datalogger.config import ConfigError, load_config, sub_endpoints


def record(sub, out: Path, duration_s: float | None = None, clock=time.monotonic, say=print) -> int:
    """Write every line `sub.recv()` gives to `out` until duration_s (or Ctrl+C). Returns how many."""
    out.parent.mkdir(parents=True, exist_ok=True)
    n, started = 0, clock()
    last_say = started
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        try:
            while duration_s is None or clock() - started < duration_s:
                line = sub.recv()
                if line:
                    f.write(line.strip() + "\n")
                    n += 1
                now = clock()
                if now - last_say >= 5:
                    last_say = now
                    f.flush()
                    say(f"  {now - started:5.0f} s: {n} messages")
        except KeyboardInterrupt:
            pass
    return n


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Record every bus message to a .jsonl file.")
    ap.add_argument("out", help="the file to write, e.g. qa/hard_scenes/C1_dark.jsonl")
    ap.add_argument("--duration", type=float, help="stop after this many seconds (default: Ctrl+C)")
    args = ap.parse_args(argv)
    try:
        endpoints = sub_endpoints(load_config())
    except ConfigError as e:
        print(f"Config error: {e}", file=sys.stderr)
        return 2
    from datalogger.bus import Subscriber          # needs pyzmq
    try:
        sub = Subscriber(endpoints)
    except RuntimeError as e:
        print(e, file=sys.stderr)
        return 2
    out = Path(args.out)
    print(f"Recording the bus ({', '.join(endpoints)}) to {out}. Start the stopwatch now. Ctrl+C to stop.")
    started = time.monotonic()
    try:
        n = record(sub, out, args.duration)
    finally:
        sub.close()
    print(f"Saved {n} messages in {time.monotonic() - started:.0f} s to {out}")
    if n == 0:
        print("Nothing arrived: is the bus running (python -m datalogger.bus) with the other modules?")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
