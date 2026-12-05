# database

Owner: Yasmin Sherif Mohamed. Week 12 of the team plan: the documentation of both databases.

VisionPath keeps its data in two places:

| | On the device | On the server |
|---|---|---|
| What | SQLite, one file: `data/visionpath.db` on the Pi | SQL Server: Azure SQL Database (free offer), or SQL Server on a laptop |
| Schema | `datalogger/schema_sqlite.sql` (13 tables) | `database/visionpath_sqlserver.sql` v2.2 (8 core + 15 ai tables, 2 views, 2 procedures) |
| Written by | the datalogger and the modules on the Pi, while the user walks | the backend (Abdelrahman): the app's accounts and settings, and what the Pi uploads |
| Times | UTC text, `2026-10-10T13:30:00.123Z` | `DATETIMEOFFSET(3)`; Cairo days through `AT TIME ZONE 'Egypt Standard Time'` |
| Diagram | | `visionpath_core.dbml`, `visionpath_ai.dbml` (paste into dbdiagram.io) |
| Tests | `tests/test_datalogger_db.py` and every datalogger test | `database/visionpath_test.sql` (run it in SSMS) |

```
 sensors and modules ──► ZeroMQ bus ──► datalogger ──► data/visionpath.db (Pi)
                                                            │  uploader (Abdelrahman), in batches
                                                            ▼
                         caregiver app ◄── backend ◄──► Azure SQL (ai.* + core.*)
 emergencies and live status go through Firebase at once; they do not wait for an upload
```

## On the device (SQLite)

`datalogger/db.py` opens the file with `foreign_keys = ON`, `journal_mode = WAL` (the logger writes while a report reads, and a power cut does not corrupt the file) and `synchronous = NORMAL`. Every table is made with `CREATE TABLE IF NOT EXISTS`, so a new table appears in an old file by itself.

| Table | One row is | Written by | Read by |
|---|---|---|---|
| `sessions` | one run of the datalogger (a walk), with the wall clock and the monotonic clock taken at the same moment | `datalogger.run` (`start_session`, `end_session`); `bootcheck --record` makes a short one for its faults | every report |
| `performance_metrics` | one number: the latency of a message, objects detected... | `datalogger.logger` | `datalogger.report`, the dashboard, `qa.gate`, `qa.anomalies` |
| `obstacles` | one tracked obstacle (upsert per `track_id`): closest distance, lowest TTC | `datalogger.logger` | `qa.e2e`, the server's daily summary |
| `alerts` | one risk alert, with the output command's channel and end-to-end latency | `datalogger.logger` | `qa.e2e`, `qa.walk_report` |
| `faults` | one fault: module, type, who found it, recovered or not | `bootcheck --record` (the watchdog later) | `qa.anomalies` |
| `blackbox_snapshots` | one black box file: near miss, fault, fall (10 s before and after) or manual | `datalogger.blackbox` | Rerun viewer, `qa.e2e` |
| `wellbeing_checks` | one "are you okay?" check and how it ended | `wellbeing.live` (`wellbeing.check.save`) | `qa.wellbeing_field`, `qa.anomalies` |
| `emergency_events` | one emergency; today the wellbeing escalations (falls and buttons join later) | `wellbeing.check.save` | `qa.wellbeing_field` |
| `device_status` | the device's health at the start of a walk, every `[device_status] every_s`, and at the end | `datalogger.status` | `python -m datalogger.status`, `qa.anomalies` |
| `location_logs` | one position | nobody yet: waits for the localization (Mariam) | |
| `routes`, `place_memory`, `landmark_matches` | the landmark memory on disk | nobody yet: the memory runs in `landmarks/` and waits for the decision on the scope (Tasneem) | |

Not on the Pi: the `core.*` tables (people and accounts live on the server), `call_attempts` (the backend sends the pushes) and `daily_summary` (the server builds it).

## On the server (Azure SQL / SQL Server), v2.2

Run `visionpath_sqlserver.sql` on an **empty** database with VisionPath chosen in the database box (Azure allows no `CREATE DATABASE` or `USE`; the script stops by itself if the box says master). Then `visionpath_test.sql` fills every table with one example, reads it back, and checks that bad data is refused: every line in the Messages tab must say OK. The Azure steps are in the Week 11 notes: Azure for Students, the free offer with "Auto-pause the database until next month", public endpoint, your IP in the firewall.

- **core** (8 tables): `languages`, `users` (with the first-run setup and the wellbeing settings), `caregivers`, `caregiver_devices`, `user_caregivers` (what each caregiver may see), `emergency_contacts`, `devices`, `user_settings` (warning distance and the safe zone: one circle, until its shape is confirmed).
- **ai** (15 tables): the same tables as the Pi, plus `call_attempts`, `daily_summary` and `device_status` with `UNIQUE (device_id, ts)`, so a status row uploaded twice is refused.
- **Views**: `core.v_user_settings` (every setting of a user in one row: the app and the Pi read this), `ai.v_device_last_status` (the last status of every device).
- **Procedures**: `ai.usp_build_daily_summary @day` (one row per user per Cairo day; the free Azure tier has no SQL Agent, so the backend calls it once a day) and `core.usp_delete_user_data @user_id` (the right to withdraw: removes the user and all their data; delete their ChromaDB fingerprints first).
- **Foreign keys**: only a parent-to-child tree cascades (a session to its rows, a route to its places, an event to its push attempts). Everything else is NO ACTION, because SQL Server refuses two cascade paths to one table. That is why deleting a user goes through the procedure.

The free offer gives 100,000 vCore seconds a month per database. Upload in batches (every few hours, or once a day), not every few minutes, so the database can pause in between; live status and emergencies go through Firebase.

## Changing a schema safely

| Change | What happens |
|---|---|
| A new table | Safe. The Pi file gets it at the next start (`IF NOT EXISTS`). On the server, add it to the script and to the test script. |
| A new column | The code keeps working: every `INSERT` names its columns and every read uses names. Make it nullable or give it a default. An existing Pi file does not get it by itself: add an `ALTER TABLE ... ADD COLUMN` or start a new file. If it must reach the server, add it there too, and the uploader maps it. |
| Renaming or removing a column | Breaks the code that uses it. Search the code first. |

After any change: `python -m unittest discover -s tests`, and on the server `visionpath_test.sql`.

## Still open

- The offline queue on the Pi (messages kept until the backend answers): waits for the message format (Tasneem) and the design (Abdelrahman: one unique id per message, marked sent only when the server confirms).
- How often the Pi uploads (Abdelrahman), and `[device_status] backend_host` once the backend is on Azure.
- `location_logs` and the landmark tables on the Pi, when the localization and the landmark memory are wired in.
