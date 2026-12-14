# datalogger

Owner: Yasmin Sherif Mohamed (database, logging, replay data)

The service that runs on the Pi. It listens to every message on the ZeroMQ bus and does two jobs:

1. **Metrics logging.** It writes detection and navigation events to the on-device SQLite database (`data/visionpath.db`) as they happen.
2. **Black box.** It keeps the last 30 s of bus messages in memory. On a near miss, a fault, a fall or a manual trigger it saves them as a replayable `.jsonl` snapshot.

## Run

You need Python 3.11 or newer, plus `pip install -r datalogger/requirements.txt` (pyzmq).

```
python -m datalogger.bus                      # window 1: development bus process (until the team's own exists)
python -m datalogger.run                      # window 2: the datalogger (Ctrl+C to stop, prints the latency report)
python -m datalogger.stub_publisher           # window 3: 60 s stub scenario at [rates] camera_hz, near miss at about 44 s
python -m datalogger.report                   # latency report of the last session (p95 against the target)
python -m datalogger.run --from-file X.jsonl  # no bus: log a recording (performance_metrics.source = replay)
python -m datalogger.blackbox_demo            # Week 2 check without the bus: prints RESULT: PASS
python -m unittest discover -s tests -v       # all tests (the bus test is skipped without pyzmq)
```

## Config

All settings are in `config/visionpath.toml`. To use another file, set `VISIONPATH_CONFIG`.

- `[bus] sub_endpoint` (5555) and `[bus] pub_endpoint` (5556) are the only places the ports are written. The code has no default endpoint.
- `[targets] latency_p95_ms` is the latency target (300 ms) checked by the report.
- `[rates] camera_hz` is the camera rate (30 Hz, proposed until measured), used by the stub publisher.
- `[datalogger]` holds the database path, the black box folder, the 30 s window, the near miss TTC (1.0 s), the 10 s cooldown and the commit interval.

## Bus format

- ZeroMQ PUB/SUB. The bus process binds two endpoints and every module connects:
  - `[bus] pub_endpoint`: modules connect here to send (the bus process's XSUB socket).
  - `[bus] sub_endpoint`: modules connect here to receive (the bus process's XPUB socket).
  - One port cannot carry both sockets, so the bus needs two ports.
- Every message is sent as two frames: `[topic, json]`.
  - The topic is the contract `msg_type`.
  - The JSON is exactly `msg.to_json()` (contract v1.0.0).
- The subscriber also accepts a single frame, either `"topic json"` or just the JSON.

## Latency report

`python -m datalogger.report` (also printed by `run` when it stops) shows p50, p95 and max latency per pipeline stage for one session.

- Latency of a message = `t_mono_ns − t_origin_ns`: the time from the sensor reading to that stage. Later stages include the earlier ones.
- PASS when the p95 of every stage is within `[targets] latency_p95_ms`.
- Stages with fewer than 20 messages (alerts, output commands) are marked: their p95 is close to the maximum.

## What goes where

| Message | Table | What is stored |
|---|---|---|
| every message (latency > 0) | `performance_metrics` | `latency_ms` = t_mono_ns − t_origin_ns, by module (source) and stage (msg_type) |
| `detection_set` | `performance_metrics` | `objects_detected` (count); hazards and model_id in `tags` |
| `track` | `obstacles` | One row per track_id (upsert): class, direction, closest distance, lowest TTC, first and last seen. Source is camera, depth, ultrasonic, or fused when the matching `fused_obstacle` lists more than one sensor |
| `risk_alert` | `alerts` | One row per alert, linked to its obstacle. Priority is `Priority.rank` (0 = critical … 4 = info). `system_fault` → alert_type system_fault, `low_confidence` → weather_degraded |
| `output_command` | `alerts` | Channel and `e2e_latency_ms` of the alert it plays |
| any message, any type | black box | Last 30 s kept. Snapshot in `data/blackbox/`, one row in `blackbox_snapshots` |

Some messages are not logged to the database:

- an unknown `msg_type` (for example a future heartbeat);
- a newer `schema_version`;
- an invalid message.

These are counted and skipped, so the service never stops on a bad message. The black box still records any message that has a `t_mono_ns`.

Rows are committed once per `flush_interval_s` (default 1 s) to limit SD card writes.

## Black box snapshot

A snapshot is JSON Lines with one message per line, exactly as it was on the bus, sorted by `t_mono_ns`. This is the replay harness format.

- **Triggers:**
  - `near_miss`: a `track` with `ttc_s` < 1.0.
  - `fault`: a `risk_alert` whose `reason.code` is `system_fault`.
  - `fall` and `manual`: called through `BlackBox.trigger()`.
- **Cooldown:** at most one snapshot of each kind every 10 s.
- **Safe write:** the file is written to a temporary name, then fsynced and renamed. A power cut never leaves half a file.
- **No video:** there are no images in the snapshot. `camera_frame.image_ref` points to an image that was not saved. A replay of a snapshot therefore starts from `detection_set`, which is enough for fusion, tracking and risk.

## Files

| File | What it is |
|---|---|
| `run.py` | The service (bus → logger + black box) |
| `report.py` | Latency report per session (p95 against the target) |
| `logger.py` | Messages → database rows |
| `blackbox.py` | 30 s ring buffer and snapshots |
| `bus.py` | ZeroMQ publisher, subscriber and the development bus process (pyzmq is imported only when used) |
| `config.py` | Reads `config/visionpath.toml` |
| `db.py` + `schema_sqlite.sql` | The 12 on-device tables and the session clock (t_mono_ns → UTC) |
| `stub_stream.py` / `stub_publisher.py` | Fake sensor stream until the real sensors arrive (Week 8) |
| `blackbox_demo.py` | Week 2 "done when" check |

## Fall black box

A fall message (`fall_msg_type`, `fall_detected` until the new message formats are agreed) saves one file with the 10 s before the fall and the 10 s after it (Malak Ibrahim). The file is written once the "after" part has arrived, or when the session closes. Everything on the bus in those 20 s goes in, the IMU messages too. The seconds are in `config/visionpath.toml`, `[datalogger]`: `fall_before_s`, `fall_after_s`.

## Device status history

In a live session the datalogger also writes the device's status to the table `device_status`: a row when the session starts, then every `[device_status] every_s` (3600 s for now; Abdelrahman: 10 min to 1 h), and one at the end. Replays, the regression gate and the tests write none.

```
python -m datalogger.status          # the last 10 rows
python -m datalogger.status --now    # write a row now and show it
```

| Column | From | Empty means |
|---|---|---|
| `internet` | can the backend be reached (`backend_host`, `backend_port`) | the backend address is not set yet |
| `cpu_temp_c`, `throttled` | `/sys/class/thermal`, `vcgencmd get_throttled` | not on a Pi |
| `disk_free_mb` | free space where the database is | |
| `camera_ok`, `ultrasonic_ok`, `detector_ok` | the health watch: 1 sending, 0 stopped | not seen yet in this session |
| `boot_check` | the last `python -m bootcheck` result | the boot check has not run |
| `gps_fix`, `battery_pct` | waits for the GPS and battery message formats (Tasneem) | always, for now |
| `synced_at` | set when the server confirmed the row (the sync, database v3) | not uploaded yet, or changed since |
