-- =====================================================================
-- VisionPath — on-device database (SQLite) for the Raspberry Pi      v3
-- Same "ai" tables as the server (SQL Server v3), adapted for SQLite.
-- datalogger/db.py builds it, and upgrades an older file (PRAGMA user_version).
--
-- Differences from the server version:
--   * Only the tables the Pi writes. Not here: core.* (lives on the
--     server), call_attempts (the backend sends the pushes),
--     daily_summary (computed on the server every night) and sync.batches.
--   * user_id is a plain integer: there is no users table on the Pi,
--     the device knows its user from config.
--   * Timestamps are TEXT in ISO 8601, always in UTC with a 'Z',
--     e.g. '2026-10-10T13:30:00.123Z'. One format everywhere keeps
--     text comparisons and ORDER BY correct.
--   * STRICT tables: a value of the wrong type is refused, as on the server.
--   * Uploaded tables carry uuid (made here, the key on the server),
--     synced_at (NULL = still to upload) and row_version. The sync sends
--     parents by uuid (session_uuid, ...), never the local integer ids.
--   * Not uploaded: performance_metrics (too many rows), location_logs
--     with for_upload = 0, and emergency_events (they reach the server
--     through the emergency API).
--   * Cleanup (datalogger/retention.py): uploaded rows older than 2 weeks
--     are deleted, rows not uploaded yet never are, and the file is kept
--     under 2 GB. Sessions with keep = 1 and the landmark memory stay.
--
-- Foreign keys are only enforced when each connection runs
-- PRAGMA foreign_keys = ON  (datalogger/db.py does this).
-- =====================================================================

CREATE TABLE IF NOT EXISTS sessions (
    session_id         INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    user_id            INTEGER NOT NULL,
    started_at         TEXT    NOT NULL,          -- wall clock at start
    monotonic_start_s  REAL,                      -- shared monotonic clock at the same moment
    ended_at           TEXT,                      -- NULL while running
    git_commit         TEXT,
    start_battery_pct  INTEGER CHECK (start_battery_pct BETWEEN 0 AND 100),
    end_battery_pct    INTEGER CHECK (end_battery_pct   BETWEEN 0 AND 100),
    distance_walked_m  REAL,
    kind               TEXT    NOT NULL DEFAULT 'live' CHECK (kind IN ('live', 'replay', 'walk_test', 'boot_check')),
    contract_version   TEXT,                      -- data contract the code ran, e.g. 1.1.0
    model_id           TEXT,                      -- detection model
    clock_source       TEXT    CHECK (clock_source IN ('ntp', 'rtc', 'unsynced')),
    keep               INTEGER NOT NULL DEFAULT 0 CHECK (keep IN (0, 1)),  -- 1 = never cleaned up (field tests)
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0, -- +1 on every change (trigger below)
    CHECK (ended_at IS NULL OR ended_at >= started_at)
) STRICT;

CREATE TABLE IF NOT EXISTS obstacles (
    obstacle_id        INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id         INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    track_id           INTEGER,
    class              TEXT,       -- contract HazardClass: curb / step / pole / pedestrian / overhead / manhole / pothole / motorbike / tuktuk / hanging_cable / vehicle / drop / unknown_obstacle
    confidence         REAL    CHECK (confidence BETWEEN 0 AND 1),
    source             TEXT    CHECK (source IN ('camera', 'depth', 'ultrasonic', 'fused')),  -- one contract SensorSource, or 'fused' when several
    distance_m         REAL,
    direction          TEXT    CHECK (direction IN ('left', 'ahead', 'right')),
    height_level       TEXT    CHECK (height_level IN ('ground', 'body', 'head')),
    drop_height_band   TEXT    CHECK (drop_height_band IN ('low', 'medium', 'high')),
    closing_speed_mps  REAL,
    ttc_s              REAL,
    hazard_score       REAL,
    first_seen         TEXT,
    last_seen          TEXT,
    lat                REAL,
    lon                REAL,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0, -- +1 on every change (trigger below)
    UNIQUE (session_id, track_id)
) STRICT;

CREATE TABLE IF NOT EXISTS faults (
    fault_id           INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id         INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    module             TEXT,       -- camera / ultrasonic / imu / gps / network / app / detector / battery
    fault_type         TEXT,       -- heartbeat_lost / self_test_failed / no_internet / app_disconnected / throttling / undervoltage
    detected_by        TEXT    CHECK (detected_by IN ('watchdog', 'self_test', 'module')),
    detected_at        TEXT    NOT NULL,
    degraded_mode      TEXT,
    user_notified      TEXT    CHECK (user_notified IN ('voice', 'haptic', 'none')),
    message            TEXT,
    recovered_at       TEXT,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0, -- +1 on every change (trigger below)
    CHECK (recovered_at IS NULL OR recovered_at >= detected_at)
) STRICT;

CREATE TABLE IF NOT EXISTS alerts (
    alert_id           INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id         INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    obstacle_id        INTEGER REFERENCES obstacles (obstacle_id),
    fault_id           INTEGER REFERENCES faults (fault_id),
    ts                 TEXT    NOT NULL,
    alert_type         TEXT    CHECK (alert_type IN ('obstacle', 'battery_low', 'system_fault', 'weather_degraded', 'fall')),
    reason_code        TEXT,       -- contract ReasonCode, e.g. ttc_below_threshold
    channel            TEXT    CHECK (channel IN ('voice', 'haptic', 'buzzer')),
    direction          TEXT,
    priority           INTEGER CHECK (priority BETWEEN 0 AND 4),   -- contract Priority.rank: 0 critical .. 4 info
    message            TEXT,
    e2e_latency_ms     REAL,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

-- One row per location_log message (1 Hz). for_upload = 1 on the rows that go to the
-- server: one every 10 s, or sooner when the user moved more than 5 m. The rest stay here.
CREATE TABLE IF NOT EXISTS location_logs (
    log_id             INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id         INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    ts                 TEXT    NOT NULL,
    method             TEXT    CHECK (method IN ('gps', 'dead_reckoning', 'loop_closed')),
    valid              INTEGER CHECK (valid IN (0, 1)),
    lat                REAL    CHECK (lat BETWEEN -90 AND 90),
    lon                REAL    CHECK (lon BETWEEN -180 AND 180),
    east_m             REAL,                      -- metres from the start / entrance anchor
    north_m            REAL,
    accuracy_m         REAL    CHECK (accuracy_m >= 0),
    age_s              REAL,
    steps              INTEGER CHECK (steps >= 0),
    for_upload         INTEGER NOT NULL DEFAULT 0 CHECK (for_upload IN (0, 1)),
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

-- Emergencies, as the emergency module sends them on the bus (emergency_event messages).
-- The datalogger upserts by event_uid. Not uploaded by the sync: the emergency API
-- (Abdelrahman's outbox) already delivered them to the server. status follows the dates.
CREATE TABLE IF NOT EXISTS emergency_events (
    event_id               INTEGER PRIMARY KEY,
    event_uid              TEXT    NOT NULL UNIQUE,  -- contract event_id
    user_id                INTEGER NOT NULL,
    session_id             INTEGER REFERENCES sessions (session_id) ON DELETE SET NULL,
    ts                     TEXT    NOT NULL,          -- triggered
    trigger_type           TEXT    CHECK (trigger_type IN ('fall', 'button', 'wellbeing', 'battery_critical', 'sos_voice', 'geofence_exit')),
    call_choice            TEXT    CHECK (call_choice IN ('ambulance', 'police', 'fire', 'caregiver')),
    confidence             REAL    CHECK (confidence BETWEEN 0 AND 1),
    lat                    REAL,
    lon                    REAL,
    accuracy_m             REAL,
    battery_pct            INTEGER CHECK (battery_pct BETWEEN 0 AND 100),
    stationary_minutes     INTEGER,
    extra_json             TEXT    CHECK (extra_json IS NULL OR json_valid(extra_json)),
    dispatched_at          TEXT,
    caregiver_notified_at  TEXT,
    failed_at              TEXT,
    acknowledged_at        TEXT,
    cancelled_at           TEXT,
    cancel_reason          TEXT,                      -- user_ok_voice / user_ok_button
    resolved_at            TEXT,
    resolve_reason         TEXT,                      -- returned_to_safe_zone
    updated_at             TEXT,
    status                 TEXT GENERATED ALWAYS AS (CASE
                               WHEN resolved_at           IS NOT NULL THEN 'resolved'
                               WHEN cancelled_at          IS NOT NULL THEN 'cancelled'
                               WHEN acknowledged_at       IS NOT NULL THEN 'acknowledged'
                               WHEN caregiver_notified_at IS NOT NULL THEN 'delivered'
                               WHEN failed_at             IS NOT NULL THEN 'failed'
                               WHEN dispatched_at         IS NOT NULL THEN 'dispatched'
                               ELSE 'triggered' END) VIRTUAL,
    CHECK (cancelled_at IS NULL OR resolved_at IS NULL)
) STRICT;

CREATE TABLE IF NOT EXISTS wellbeing_checks (
    check_id             INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    user_id              INTEGER NOT NULL,
    session_id           INTEGER REFERENCES sessions (session_id) ON DELETE CASCADE,
    stationary_since     TEXT,
    interval_min         INTEGER,
    started_at           TEXT    NOT NULL,
    lat                  REAL,
    lon                  REAL,
    attempts             INTEGER CHECK (attempts BETWEEN 1 AND 2),
    outcome              TEXT    CHECK (outcome IN ('okay_voice', 'okay_button', 'escalated', 'overridden_by_fall')),
    responded_at         TEXT,
    emergency_event_id   INTEGER REFERENCES emergency_events (event_id) ON DELETE SET NULL,
    notification_status  TEXT    CHECK (notification_status IN ('not_needed', 'queued', 'sent', 'acknowledged', 'failed')),
    ended_at             TEXT,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

CREATE TABLE IF NOT EXISTS blackbox_snapshots (
    snapshot_id         INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id          INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    ts                  TEXT    NOT NULL,
    trigger_type        TEXT    CHECK (trigger_type IN ('fall', 'near_miss', 'fault', 'manual')),
    duration_s          INTEGER NOT NULL DEFAULT 30 CHECK (duration_s > 0),
    file_path           TEXT,
    file_size_kb        INTEGER,
    emergency_event_id  INTEGER REFERENCES emergency_events (event_id) ON DELETE SET NULL,
    obstacle_id         INTEGER REFERENCES obstacles (obstacle_id),
    fault_id            INTEGER REFERENCES faults (fault_id),
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

-- Not uploaded: one row per message (latency), far too many for the server.
-- Cleaned up after 2 weeks like the rest (sessions with keep = 1 stay).
CREATE TABLE IF NOT EXISTS performance_metrics (
    metric_id   INTEGER PRIMARY KEY,
    session_id  INTEGER REFERENCES sessions (session_id) ON DELETE CASCADE,
    ts          TEXT    NOT NULL,
    frame_id    INTEGER,
    module      TEXT,
    metric      TEXT,
    stage       TEXT,
    value       REAL    NOT NULL,
    unit        TEXT,
    source      TEXT    CHECK (source IN ('live', 'replay', 'walk_test')),
    tags        TEXT    CHECK (tags IS NULL OR json_valid(tags))
) STRICT;

-- Landmark memory: kept for good (not cleaned up), it is what makes a route familiar.
CREATE TABLE IF NOT EXISTS routes (
    route_id           INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    user_id            INTEGER NOT NULL,
    name               TEXT,
    times_walked       INTEGER NOT NULL DEFAULT 1,
    is_known           INTEGER NOT NULL DEFAULT 0 CHECK (is_known IN (0, 1)),
    created_at         TEXT    NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now')),
    last_walked_at     TEXT,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

CREATE TABLE IF NOT EXISTS place_memory (
    place_id           INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    user_id            INTEGER,
    route_id           INTEGER REFERENCES routes (route_id) ON DELETE CASCADE,
    chroma_id          TEXT    UNIQUE,            -- id of the fingerprint in the landmark store
    hazard             TEXT,                      -- contract HazardClass of the landmark
    order_in_route     INTEGER,
    position_source    TEXT    CHECK (position_source IN ('gps', 'dead_reckoning', 'loop_closed')),
    lat                REAL,
    lon                REAL,
    east_m             REAL,                      -- localization map metres
    north_m            REAL,
    times_matched      INTEGER NOT NULL DEFAULT 0,
    first_seen         TEXT,
    last_matched_at    TEXT,
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

CREATE TABLE IF NOT EXISTS landmark_matches (
    match_id              INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id            INTEGER NOT NULL REFERENCES sessions (session_id) ON DELETE CASCADE,
    place_id              INTEGER NOT NULL REFERENCES place_memory (place_id) ON DELETE CASCADE,
    ts                    TEXT    NOT NULL,
    track_id              INTEGER,
    similarity            REAL    CHECK (similarity BETWEEN 0 AND 1),
    accepted              INTEGER CHECK (accepted IN (0, 1)),
    sent_to_loop_closure  INTEGER CHECK (sent_to_loop_closure IN (0, 1)),
    is_correct            INTEGER CHECK (is_correct IN (0, 1)),
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

-- Device status history: one row at the start of a live session, then every
-- [device_status] every_s, and one at the end. NULL = not known yet.
CREATE TABLE IF NOT EXISTS device_status (
    status_id          INTEGER PRIMARY KEY,
    uuid               TEXT    NOT NULL UNIQUE DEFAULT (lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4' || substr(lower(hex(randomblob(2))), 2) || '-' || substr('89ab', 1 + (abs(random()) % 4), 1) || substr(lower(hex(randomblob(2))), 2) || '-' || lower(hex(randomblob(6)))),
    session_id         INTEGER REFERENCES sessions (session_id) ON DELETE SET NULL,
    ts                 TEXT    NOT NULL,
    reason             TEXT    CHECK (reason IN ('start', 'every', 'end', 'now')),
    internet           INTEGER CHECK (internet IN (0, 1)),        -- the backend answered
    cpu_temp_c         REAL,
    throttled          INTEGER CHECK (throttled IN (0, 1)),       -- the Pi slowed itself down
    disk_free_mb       REAL,
    camera_ok          INTEGER CHECK (camera_ok IN (0, 1)),
    ultrasonic_ok      INTEGER CHECK (ultrasonic_ok IN (0, 1)),
    detector_ok        INTEGER CHECK (detector_ok IN (0, 1)),
    boot_check         TEXT,                       -- result of the last boot health check
    gps_fix            INTEGER CHECK (gps_fix IN (0, 1)),
    battery_pct        INTEGER CHECK (battery_pct BETWEEN 0 AND 100),
    synced_at          TEXT,                      -- NULL = not uploaded yet (or changed since)
    row_version        INTEGER NOT NULL DEFAULT 0  -- +1 on every change (trigger below)
) STRICT;

-- Upload bookkeeping: any change to an uploaded row marks it for upload again.
-- The sync marks a row uploaded only if row_version is still the one it sent.

CREATE TRIGGER IF NOT EXISTS trg_sessions_dirty AFTER UPDATE ON sessions
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE sessions SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_routes_dirty AFTER UPDATE ON routes
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE routes SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_place_memory_dirty AFTER UPDATE ON place_memory
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE place_memory SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_faults_dirty AFTER UPDATE ON faults
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE faults SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_obstacles_dirty AFTER UPDATE ON obstacles
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE obstacles SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_alerts_dirty AFTER UPDATE ON alerts
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE alerts SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_location_logs_dirty AFTER UPDATE ON location_logs
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE location_logs SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_wellbeing_checks_dirty AFTER UPDATE ON wellbeing_checks
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE wellbeing_checks SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_blackbox_snapshots_dirty AFTER UPDATE ON blackbox_snapshots
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE blackbox_snapshots SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_landmark_matches_dirty AFTER UPDATE ON landmark_matches
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE landmark_matches SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

CREATE TRIGGER IF NOT EXISTS trg_device_status_dirty AFTER UPDATE ON device_status
FOR EACH ROW WHEN NEW.synced_at IS OLD.synced_at AND NEW.row_version = OLD.row_version
BEGIN
    UPDATE device_status SET synced_at = NULL, row_version = OLD.row_version + 1 WHERE rowid = NEW.rowid;
END;

-- Indexes on foreign keys and common lookups
CREATE INDEX IF NOT EXISTS ix_obstacles_session ON obstacles (session_id);
CREATE INDEX IF NOT EXISTS ix_faults_session    ON faults (session_id, detected_at);
CREATE INDEX IF NOT EXISTS ix_alerts_session    ON alerts (session_id, ts);
CREATE INDEX IF NOT EXISTS ix_alerts_obstacle   ON alerts (obstacle_id);
CREATE INDEX IF NOT EXISTS ix_alerts_fault      ON alerts (fault_id);
CREATE INDEX IF NOT EXISTS ix_loc_session       ON location_logs (session_id, ts);
CREATE INDEX IF NOT EXISTS ix_ee_session        ON emergency_events (session_id);
CREATE INDEX IF NOT EXISTS ix_ee_ts             ON emergency_events (ts);
CREATE INDEX IF NOT EXISTS ix_wb_session        ON wellbeing_checks (session_id);
CREATE INDEX IF NOT EXISTS ix_wb_event          ON wellbeing_checks (emergency_event_id);
CREATE INDEX IF NOT EXISTS ix_bb_session        ON blackbox_snapshots (session_id);
CREATE INDEX IF NOT EXISTS ix_bb_event          ON blackbox_snapshots (emergency_event_id);
CREATE INDEX IF NOT EXISTS ix_bb_obstacle       ON blackbox_snapshots (obstacle_id);
CREATE INDEX IF NOT EXISTS ix_bb_fault          ON blackbox_snapshots (fault_id);
CREATE INDEX IF NOT EXISTS ix_pm_metric         ON performance_metrics (metric, module, ts);
CREATE INDEX IF NOT EXISTS ix_pm_session        ON performance_metrics (session_id);
CREATE INDEX IF NOT EXISTS ix_place_route       ON place_memory (route_id);
CREATE INDEX IF NOT EXISTS ix_lm_session        ON landmark_matches (session_id);
CREATE INDEX IF NOT EXISTS ix_lm_place          ON landmark_matches (place_id);
CREATE INDEX IF NOT EXISTS ix_status_ts         ON device_status (ts);
CREATE INDEX IF NOT EXISTS ix_status_session    ON device_status (session_id);
CREATE INDEX IF NOT EXISTS ix_sessions_unsynced ON sessions (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_routes_unsynced ON routes (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_place_memory_unsynced ON place_memory (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_faults_unsynced ON faults (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_obstacles_unsynced ON obstacles (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_alerts_unsynced ON alerts (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_location_logs_unsynced ON location_logs (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_wellbeing_checks_unsynced ON wellbeing_checks (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_blackbox_snapshots_unsynced ON blackbox_snapshots (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_landmark_matches_unsynced ON landmark_matches (synced_at) WHERE synced_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_device_status_unsynced ON device_status (synced_at) WHERE synced_at IS NULL;
