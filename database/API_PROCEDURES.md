# Database procedures for the backend (v3.0)

For Abdelrahman. Every endpoint we agreed on maps to one procedure in `database/visionpath_sqlserver.sql`.
Errors are raised with `THROW`, and the number says the HTTP code to return:

| Error number | HTTP | Meaning |
|---|---|---|
| 50400 | 400 | bad input (the message says what); nothing was saved |
| 50403 | 403 | the device is not paired to a user yet |
| 50404 | 404 | unknown device |
| anything else | 500 | a real error (a CHECK or a foreign key): log it |

All times in and out are UTC. The Pi sends ISO text with a `Z` (`2026-12-12T10:30:00.123Z`); SQL Server reads it as `DATETIMEOFFSET`.

## Devices and pairing

### `POST /devices/register {"serial_number"}` → `core.usp_register_device`

| Parameter | Type | |
|---|---|---|
| `@serial_number` | `VARCHAR(50)` | required |
| `@hw_version`, `@fw_version` | `VARCHAR(20)` | optional; kept if NULL |

Safe to call again. Returns one row: `device_id, serial_number, user_id, paired`.

### `make_device_certs.py` → `core.usp_save_pairing_code`

| Parameter | Type | |
|---|---|---|
| `@serial_number` | `VARCHAR(50)` | adds the device if it is new |
| `@code_hash` | `VARBINARY(32)` | `SHA-256(salt + code)`, the code as UTF-8 bytes |
| `@salt` | `VARBINARY(16)` | `os.urandom(16)`, new for every code |

Resets the wrong-code counter. No result.

```python
salt = os.urandom(16)
code_hash = hashlib.sha256(salt + code.encode("utf-8")).digest()
cur.execute("EXEC core.usp_save_pairing_code @serial_number=?, @code_hash=?, @salt=?", serial, code_hash, salt)
```

### Pairing from the app → `core.usp_get_pairing_salt`, then `core.usp_pair_device`

1. `EXEC core.usp_get_pairing_salt @serial_number=?` → `pairing_salt, locked` (no row = unknown device; NULL salt = no code saved).
2. Hash what the caregiver typed: `hashlib.sha256(salt + typed.encode("utf-8")).digest()`.
3. `EXEC core.usp_pair_device @serial_number=?, @code_hash=?, @user_id=?` → one row `result, device_id, attempts_left`:

| `result` | Meaning | HTTP |
|---|---|---|
| `paired` | done; the code is cleared, it cannot be used again | 200 |
| `wrong_code` | `attempts_left` tries remain | 400 |
| `locked` | 5 wrong codes: a new code must be saved | 423 (or 403) |
| `no_code` | no code saved for this device (or already paired) | 400 |
| `unknown_device` / `unknown_user` | | 404 |

## Settings

### `GET /devices/{serial}/settings` → `core.usp_get_device_settings @serial_number`

One row with every column of `core.v_user_settings`, the last one being `settings_version`. No row = unknown device or not paired yet (404). `settings_version` goes up by itself (two triggers) whenever anything in `core.user_settings` or a setting kept in `core.users` changes, so `san_agent` only has to compare it with the version it already has.

### `POST /devices/{serial}/settings/ack {"settings_version": n}` → `core.usp_ack_device_settings`

| Parameter | Type |
|---|---|
| `@serial_number` | `VARCHAR(50)` |
| `@settings_version` | `INT` |

Saves it in `core.devices.settings_acked_version` (and `settings_acked_at`). 50404 if the device is unknown.

## Upload from the Pi

### `POST /devices/{serial}/sync` → `sync.usp_ingest_batch`

| Parameter | Type |
|---|---|
| `@serial_number` | `VARCHAR(50)` (from the URL) |
| `@batch` | `NVARCHAR(MAX)`: the request body as it came |

Body:

```json
{"batch_id": "6f1c2a9e-4b7d-4e15-9a3b-2c8d1e0f5a77",
 "tables": {"sessions": [{"uuid": "...", "started_at": "2026-12-12T08:00:00.000Z", "kind": "live"}],
            "obstacles": [{"uuid": "...", "session_uuid": "...", "track_id": 7, "class": "pole"}]},
 "counts": {"sessions": 1, "obstacles": 1}}
```

Rules (all checked before anything is written; any error = nothing saved):

- the device must exist (50404) and be paired (50403);
- `batch_id` is a uuid; `counts` must match the rows of every table exactly; at most **500 rows** per batch (50400);
- only the tables below; every row has a `uuid`; a parent (`session_uuid`, `obstacle_uuid`, `fault_uuid`, `route_uuid`, `place_uuid`) must already be on the server, or earlier in the same batch, and belong to this device (or its user);
- a row whose uuid is new is inserted (**new**); a known uuid is updated with the Pi's latest values (**duplicate**). A row counts as uploaded when new + duplicate = sent;
- the same `batch_id` sent again is processed again (all duplicates) and `sync.batches.times_received` goes up.

Two results come back:

1. one row per table sent: `table_name, rows_new, rows_duplicate` → the reply `{"batch_id", "tables": {name: {"new", "duplicate"}}}`;
2. `summary_day`: past Cairo days that got late rows → `EXEC ai.usp_build_daily_summary @day = ?` for each.

```python
cur.execute("EXEC sync.usp_ingest_batch @serial_number=?, @batch=?", serial, body_text)
tables = {r.table_name: {"new": r.rows_new, "duplicate": r.rows_duplicate} for r in cur.fetchall()}
cur.nextset()
days = [r.summary_day for r in cur.fetchall()]
conn.commit()
for day in days:
    cur.execute("EXEC ai.usp_build_daily_summary @day=?", day); conn.commit()
```

Fields per table (the same names as the Pi's columns; parents by uuid; `user_id` / `device_id` come from the device, never from the Pi). Any field may be missing or null unless the table needs it:

| Table | Fields |
|---|---|
| `sessions` | `uuid`, `started_at`, `monotonic_start_s`, `ended_at`, `git_commit`, `start_battery_pct`, `end_battery_pct`, `distance_walked_m`, `kind`, `contract_version`, `model_id`, `clock_source` |
| `routes` | `uuid`, `name`, `times_walked`, `is_known`, `created_at`, `last_walked_at` |
| `place_memory` | `uuid`, `route_uuid` (optional, → routes), `chroma_id`, `hazard`, `order_in_route`, `position_source`, `lat`, `lon`, `east_m`, `north_m`, `times_matched`, `first_seen`, `last_matched_at` |
| `faults` | `uuid`, `session_uuid` (required, → sessions), `module`, `fault_type`, `detected_by`, `detected_at`, `degraded_mode`, `user_notified`, `message`, `recovered_at` |
| `obstacles` | `uuid`, `session_uuid` (required, → sessions), `track_id`, `class`, `confidence`, `source`, `distance_m`, `direction`, `height_level`, `drop_height_band`, `closing_speed_mps`, `ttc_s`, `hazard_score`, `first_seen`, `last_seen`, `lat`, `lon` |
| `alerts` | `uuid`, `session_uuid` (required, → sessions), `obstacle_uuid` (optional, → obstacles), `fault_uuid` (optional, → faults), `ts`, `alert_type`, `reason_code`, `channel`, `direction`, `priority`, `message`, `e2e_latency_ms` |
| `location_logs` | `uuid`, `session_uuid` (required, → sessions), `ts`, `method`, `valid`, `lat`, `lon`, `east_m`, `north_m`, `accuracy_m`, `age_s`, `steps` |
| `wellbeing_checks` | `uuid`, `session_uuid` (optional, → sessions), `emergency_event_uid`, `stationary_since`, `interval_min`, `started_at`, `lat`, `lon`, `attempts`, `outcome`, `responded_at`, `notification_status`, `ended_at` |
| `blackbox_snapshots` | `uuid`, `session_uuid` (required, → sessions), `emergency_event_uid`, `obstacle_uuid` (optional, → obstacles), `fault_uuid` (optional, → faults), `ts`, `trigger_type`, `duration_s`, `file_path`, `file_size_kb` |
| `landmark_matches` | `uuid`, `session_uuid` (required, → sessions), `place_uuid` (required, → place_memory), `ts`, `track_id`, `similarity`, `accepted`, `sent_to_loop_closure`, `is_correct` |
| `device_status` | `uuid`, `session_uuid` (optional, → sessions), `ts`, `reason`, `internet`, `cpu_temp_c`, `throttled`, `disk_free_mb`, `camera_ok`, `ultrasonic_ok`, `detector_ok`, `boot_check`, `gps_fix`, `battery_pct` |

Not uploaded: `emergency_events` (they come through the emergency API below) and `performance_metrics` (stays on the Pi). `wellbeing_checks` and `blackbox_snapshots` carry `emergency_event_uid`; the procedure links them to the emergency as soon as it is on the server.

## Emergencies (written by the emergency API, not by the upload)

Insert / update `ai.emergency_events` directly, keyed by `event_uid` = the contract `event_id`:

| API | Columns |
|---|---|
| `POST /devices/{serial}/emergencies` | `event_uid`, `user_id` + `device_id` (from the serial), `ts` (when it was triggered on the Pi), `trigger_type` (= `kind`), `call_choice`, `confidence`, `lat`, `lon`, `accuracy_m`, `battery_pct`, `stationary_minutes`; any other field → `extra_json` |
| `/cancel` | `cancelled_at`, `cancel_reason` (`user_ok_voice` / `user_ok_button`) |
| `/resolve` | `resolved_at`, `resolve_reason` (`returned_to_safe_zone`) |
| `/call` | `call_choice` |
| dispatch / delivery / failure / acknowledge | `dispatched_at`, `caregiver_notified_at` (+ `notified_is_estimate = 1` when it is the Firebase receipt time), `failed_at`, `acknowledged_at`, `acknowledged_by` |

Never write `status`: it is computed from the dates (resolved > cancelled > acknowledged > delivered > failed > dispatched > triggered). An emergency is either cancelled or resolved, not both. `ai.v_emergency_timeline` gives `delivery_s` and `within_30s` (R7).

## Other procedures

- `ai.usp_build_daily_summary @day DATE`: every night at 00:05 for yesterday, and for every day the upload returns.
- `core.usp_delete_user_data @user_id INT`: deletes a user and all their data (delete their landmark fingerprints from the store first).
