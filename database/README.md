# database

Owner: Yasmin Sherif Mohamed. Version 3.0 (data contract 1.1.0).

VisionPath keeps its data in two places:

| | On the device | On the server |
|---|---|---|
| What | SQLite, one file under `/data/san` on the Pi (`data/visionpath.db` on a laptop) | SQL Server: Azure SQL Database (free offer), or SQL Server on a laptop |
| Schema | `datalogger/schema_sqlite.sql` v3 (13 STRICT tables) | `database/visionpath_sqlserver.sql` v3.0 (8 core + 15 ai + 1 sync tables, 3 views, 2 triggers, 9 procedures) |
| Upgrade | `datalogger/db.py` upgrades an old file by itself (`PRAGMA user_version`) | `database/upgrade_v2_2_to_v3.sql`, once, on a v2.2 database |
| Written by | the datalogger and the modules on the Pi, while the user walks | the backend (Abdelrahman): the app's accounts and settings, the emergency API, and the uploads from the Pi |
| Times | UTC text, `2026-10-10T13:30:00.123Z` | `DATETIMEOFFSET(3)`; Cairo days through `AT TIME ZONE 'Egypt Standard Time'` |
| Diagram | `visionpath_pi.dbml` | `visionpath_core.dbml`, `visionpath_ai.dbml` (paste into dbdiagram.io) |
| Tests | `tests/test_database_v3.py`, `tests/test_datalogger_db.py` and every datalogger test | `database/visionpath_test.sql` (run it in SSMS) |
| For the backend | | `database/API_PROCEDURES.md`: every procedure, its parameters and its answers |

```
 sensors and modules ──► ZeroMQ bus ──► datalogger ──► visionpath.db (Pi, /data/san)
                                                            │  POST /devices/{serial}/sync at 00:05 and 14:00
                                                            ▼  (rows by uuid, at most 500 per batch)
                         caregiver app ◄── backend ◄──► Azure SQL (core.* + ai.* + sync.*)
 emergencies go straight to the backend through the outbox (emergency API); live location
 through the heartbeat every 30 s. Neither waits for an upload.
```

## What changed in v3

| | Why |
|---|---|
| A `uuid` on every row the Pi uploads (made on the Pi), unique on the server | the same row sent twice is found and updated, never copied |
| `sync.usp_ingest_batch`: one batch of rows (JSON) in one transaction, with new / duplicate counts | the upload agreed with Abdelrahman: wrong counts or rows of another device are refused and nothing is saved |
| Emergencies: `event_uid` (the contract `event_id`), the API kinds (`fall`, `button`, `wellbeing`, `battery_critical`, `sos_voice`, `geofence_exit`), `call_choice`, `dispatched_at`, `failed_at`, `cancelled_at` and reasons, `extra_json`; `status` is computed from the dates | one name for each kind everywhere; the status can never disagree with the dates; R7 (`dispatched_at` to `caregiver_notified_at`) in `ai.v_emergency_timeline` |
| Pairing: `pairing_code_hash` + `pairing_salt` + a lock after 5 wrong codes, and procedures to register and pair | only a hash of the QR code is stored; guessing is stopped |
| `settings_version`, raised by two triggers on every settings change, and `settings_acked_version` per device | the Pi knows when to pull its settings again, and the backend knows which version it has |
| `location_logs`: method, valid, east / north metres, age, steps | the `location_log` message of the localization (Mariam) |
| Sessions: device, kind (live / replay / walk_test / boot_check), contract version, model, clock source | every walk says what recorded it and whether its clock can be trusted |
| Landmark memory: `place_memory.user_id`, `hazard`, `east_m` / `north_m`; `landmark_matches.similarity`, `track_id` | matches what `landmarks/` stores (hazard classes, similarity 0..1, map metres) |
| Pi: STRICT tables, `synced_at` + `row_version` + a trigger per uploaded table, `for_upload` on locations, `keep` on sessions, cleanup after 2 weeks under 2 GB | wrong types are refused like on the server; a row changed after its upload goes again; the Pi never fills up and never deletes what the server does not have |

## On the device (SQLite)

`datalogger/db.py` opens the file with `foreign_keys = ON`, `journal_mode = WAL` (the logger writes while a report reads, and a power cut does not corrupt the file) and `synchronous = NORMAL`, then looks at `PRAGMA user_version`:

- **3**: nothing to do (missing indexes or triggers are added, `IF NOT EXISTS`).
- **0 with tables** (a file from before v3): it saves a copy next to it (`<name>.v2-backup.db`), then rebuilds every table as v3 and copies the rows in **one transaction**. If anything fails, the file is left exactly as it was.
- **higher than 3** (a file from newer code): refused, pull the latest code.

| Table | One row is | Uploaded |
|---|---|---|
| `sessions` | one walk (one run of the datalogger), with the wall clock and the monotonic clock taken at the same moment | yes |
| `obstacles`, `alerts`, `faults` | a tracked obstacle (upsert per `track_id`), a risk alert, a fault | yes |
| `location_logs` | one `location_log` message (1 Hz) | only rows with `for_upload = 1` (every 10 s, or after 5 m) |
| `wellbeing_checks`, `blackbox_snapshots`, `device_status` | a wellbeing check, a black box file, the device's health | yes |
| `routes`, `place_memory`, `landmark_matches` | the landmark memory | yes (never cleaned up, except matches with their walk) |
| `emergency_events` | one emergency (upsert by `event_uid`), status from its dates | no: the emergency API (outbox) delivers them |
| `performance_metrics` | one number: a message's latency, objects detected... | no: one row per message, far too many |

How the upload knows what to send: `synced_at` is NULL until the server confirmed the row. A trigger on every uploaded table sets it back to NULL (and raises `row_version`) whenever the row changes, so a walk that ends after its first upload goes again. The sync client marks a row uploaded only if its `row_version` is still the one it sent. Parents are sent by uuid (`session_uuid`, `obstacle_uuid`, `route_uuid`, ...), never by the local integer ids.

Cleanup (`datalogger/retention.py`, `python -m datalogger.retention --db <file> [--dry-run]`): walks older than **2 weeks** whose rows are all uploaded are deleted with everything in them (and their black box files); emergencies older than 2 weeks too. Rows not uploaded yet are **never** deleted. Sessions with `keep = 1` (field tests) and the landmark memory stay. If the data is still over **2 GB**, the oldest local-only rows go first, then the oldest uploaded walks.

## On the server (Azure SQL / SQL Server), v3.0

New, empty database: run `visionpath_sqlserver.sql` with VisionPath chosen in the database box (Azure allows no `CREATE DATABASE` or `USE`; the script stops by itself if the box says master). A database already built with v2.2: run `upgrade_v2_2_to_v3.sql` instead (Part A changes the tables in one transaction and keeps the data; Part B makes the views, triggers and procedures). Then `visionpath_test.sql`: it fills every table with one example, reads it back, checks that bad data is refused, and tries pairing, settings and uploads. Every line in the Messages tab must say OK.

- **core** (8 tables): `languages`, `users` (first-run setup and wellbeing settings), `caregivers`, `caregiver_devices`, `user_caregivers` (what each caregiver may see), `emergency_contacts`, `devices` (pairing code hash, settings acknowledged, last upload), `user_settings` (warning distance, the safe zone circle, `settings_version`).
- **ai** (15 tables): the same tables as the Pi, plus `call_attempts`, `daily_summary`, and `device_status` with `UNIQUE (device_id, ts)`.
- **sync** (1 table): `batches`, one row per upload batch.
- **Views**: `core.v_user_settings` (every setting of a user in one row, with `settings_version`), `ai.v_device_last_status` (last status, last upload), `ai.v_emergency_timeline` (status and delivery time of every emergency, `within_30s` for R7).
- **Procedures** (details in `API_PROCEDURES.md`): `sync.usp_ingest_batch`, `core.usp_register_device`, `core.usp_save_pairing_code`, `core.usp_get_pairing_salt`, `core.usp_pair_device`, `core.usp_get_device_settings`, `core.usp_ack_device_settings`, `ai.usp_build_daily_summary`, `core.usp_delete_user_data`.
- **Foreign keys**: only a parent-to-child tree cascades (a session to its rows, a route to its places, an event to its push attempts, a device to its status rows and batches). Everything else is NO ACTION, because SQL Server refuses two cascade paths to one table. That is why deleting a user goes through the procedure.

The free offer gives 100,000 vCore seconds a month per database. The Pi uploads twice a day (00:05 and 14:00 Cairo), so the database can pause in between.

## Changing a schema safely

| Change | What happens |
|---|---|
| A new table | On the Pi: add it to `schema_sqlite.sql` (STRICT); a v3 file gets it at the next start. If it is uploaded, give it `uuid`, `synced_at`, `row_version` and a dirty trigger, add it to `SYNCED_TABLES` and to `sync.usp_ingest_batch`. On the server: add it to the script, the upgrade script and the test script. |
| A new column | Nullable or with a default. On the Pi a v3 file does not get it by itself: raise `DB_VERSION` and add a step to `migrate()`. If it is uploaded, add it to the ingest procedure too. |
| Renaming or removing a column | Breaks the code that uses it. Search the code first, then do it as a new version with an upgrade step. |

After any change: `python -m unittest discover -s tests`, and on the server `visionpath_test.sql`.

## Still open

- Row level security (each caregiver sees only their users): waits for the per-caregiver login in the app (Baraa) and the backend on v3 (Abdelrahman).
- `performance_metrics` on the server: only summaries (latency histograms) will be uploaded, later.
- The final DuckDNS name of the backend, for the Pi's `san_config.json`.
