/* =====================================================================
   VisionPath — upgrade a v2.2 database to v3.0 (Azure SQL Database / SQL Server)
   Run this ONCE on a database that was built with visionpath_sqlserver.sql v2.2.
   (A new, empty database: run visionpath_sqlserver.sql v3.0 instead.)

   Part A changes the tables in ONE transaction: if any step fails, everything
   is rolled back and the database stays v2.2. Part B (re)creates the views,
   triggers and procedures and is safe to run again.

   Existing data is kept:
     * every uploaded table gets a uuid for its old rows
     * emergencies: ambulance_button / contact_button -> button (+ call_choice),
       critical_battery -> battery_critical; the old status column becomes
       dates (cancelled_at, dispatched_at, resolved_at) and a computed status
     * place_memory: rel_x_m / rel_y_m -> east_m / north_m, vio -> dead_reckoning,
       place_type -> hazard (stairs -> step, the others have no hazard)
     * landmark_matches: ChromaDB distance -> similarity (1 - distance)
   ===================================================================== */
DECLARE @db SYSNAME = DB_NAME();
IF @db IN (N'master', N'tempdb', N'model', N'msdb')
BEGIN
    RAISERROR(N'STOP: you are connected to the %s database. Choose VisionPath in the database box at the top of the query window, then run again. Nothing was changed.', 16, 1, @db);
    SET NOEXEC ON;
END
ELSE IF OBJECT_ID(N'ai.sessions') IS NULL
BEGIN
    RAISERROR(N'STOP: this database has no VisionPath tables. For a new database run visionpath_sqlserver.sql (v3.0) instead. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
ELSE IF COL_LENGTH(N'ai.sessions', N'uuid') IS NOT NULL
BEGIN
    RAISERROR(N'STOP: this database is already v3. Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
ELSE IF OBJECT_ID(N'core.user_settings') IS NULL OR OBJECT_ID(N'ai.device_status') IS NULL
     OR OBJECT_ID(N'core.v_user_settings') IS NULL
BEGIN
    RAISERROR(N'STOP: this database is older than v2.2 (no core.user_settings / ai.device_status). This script only upgrades v2.2. For a database with no data you need, build a new one with visionpath_sqlserver.sql (v3.0). Nothing was changed.', 16, 1);
    SET NOEXEC ON;
END
GO

-- =====================================================================
-- PART A: tables (one transaction)
-- =====================================================================
SET XACT_ABORT ON;
BEGIN TRANSACTION;
IF SCHEMA_ID(N'sync') IS NULL EXEC (N'CREATE SCHEMA sync');
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A1) devices: pairing code, settings acknowledgement, last upload
ALTER TABLE core.devices ADD
    pairing_code_hash        VARBINARY(32)     NULL,
    pairing_salt             VARBINARY(16)     NULL,
    pairing_failed_attempts  SMALLINT          NOT NULL CONSTRAINT DF_devices_pair_fails DEFAULT (0),
    paired_at                DATETIMEOFFSET(3) NULL,
    settings_acked_version   INT               NULL,
    settings_acked_at        DATETIMEOFFSET(3) NULL,
    last_sync_at             DATETIMEOFFSET(3) NULL;
ALTER TABLE core.user_settings ADD
    settings_version         INT               NOT NULL CONSTRAINT DF_us_version DEFAULT (1);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE core.devices ADD
    CONSTRAINT CK_devices_pair_pair  CHECK ((pairing_code_hash IS NULL AND pairing_salt IS NULL)
                                         OR (pairing_code_hash IS NOT NULL AND pairing_salt IS NOT NULL)),
    CONSTRAINT CK_devices_pair_len   CHECK (pairing_code_hash IS NULL
                                         OR (DATALENGTH(pairing_code_hash) = 32 AND DATALENGTH(pairing_salt) = 16)),
    CONSTRAINT CK_devices_pair_fails CHECK (pairing_failed_attempts BETWEEN 0 AND 5);
ALTER TABLE core.user_settings ADD
    CONSTRAINT CK_us_version CHECK (settings_version >= 1);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A2) sessions: which vest, what kind of walk, which contract / model, clock
ALTER TABLE ai.sessions ADD
    device_id          INT               NULL,
    kind               VARCHAR(10)       NOT NULL CONSTRAINT DF_sessions_kind DEFAULT ('live'),
    contract_version   VARCHAR(10)       NULL,
    model_id           VARCHAR(60)       NULL,
    clock_source       VARCHAR(10)       NULL,
    received_at        DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_sessions_received DEFAULT (SYSDATETIMEOFFSET());
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.sessions ADD
    CONSTRAINT FK_sessions_device FOREIGN KEY (device_id) REFERENCES core.devices (device_id),
    CONSTRAINT CK_sessions_kind   CHECK (kind IN ('live', 'replay', 'walk_test', 'boot_check')),
    CONSTRAINT CK_sessions_clock  CHECK (clock_source IN ('ntp', 'rtc', 'unsynced'));
-- old walks: the device from their status rows, or the user's only device
UPDATE s SET device_id = x.device_id
FROM ai.sessions AS s
CROSS APPLY (SELECT TOP 1 d.device_id FROM ai.device_status AS d WHERE d.session_id = s.session_id) AS x
WHERE s.device_id IS NULL;
UPDATE s SET device_id = d.device_id
FROM ai.sessions AS s
JOIN core.devices AS d ON d.user_id = s.user_id
WHERE s.device_id IS NULL
  AND (SELECT COUNT(*) FROM core.devices AS d2 WHERE d2.user_id = s.user_id) = 1;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A3) a uuid for every row of the uploaded tables (old rows get a new one)
ALTER TABLE ai.sessions ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.obstacles ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.faults ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.alerts ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.location_logs ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.wellbeing_checks ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.blackbox_snapshots ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.routes ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.place_memory ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.landmark_matches ADD uuid UNIQUEIDENTIFIER NULL;
ALTER TABLE ai.device_status ADD uuid UNIQUEIDENTIFIER NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
UPDATE ai.sessions SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.obstacles SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.faults SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.alerts SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.location_logs SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.wellbeing_checks SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.blackbox_snapshots SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.routes SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.place_memory SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.landmark_matches SET uuid = NEWID() WHERE uuid IS NULL;
UPDATE ai.device_status SET uuid = NEWID() WHERE uuid IS NULL;
ALTER TABLE ai.sessions ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.obstacles ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.faults ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.alerts ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.location_logs ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.wellbeing_checks ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.blackbox_snapshots ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.routes ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.place_memory ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.landmark_matches ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
ALTER TABLE ai.device_status ALTER COLUMN uuid UNIQUEIDENTIFIER NOT NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.sessions ADD CONSTRAINT DF_sessions_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_sessions_uuid UNIQUE (uuid);
ALTER TABLE ai.obstacles ADD CONSTRAINT DF_obstacles_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_obstacles_uuid UNIQUE (uuid);
ALTER TABLE ai.faults ADD CONSTRAINT DF_faults_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_faults_uuid UNIQUE (uuid);
ALTER TABLE ai.alerts ADD CONSTRAINT DF_alerts_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_alerts_uuid UNIQUE (uuid);
ALTER TABLE ai.location_logs ADD CONSTRAINT DF_location_logs_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_location_logs_uuid UNIQUE (uuid);
ALTER TABLE ai.wellbeing_checks ADD CONSTRAINT DF_wellbeing_checks_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_wellbeing_checks_uuid UNIQUE (uuid);
ALTER TABLE ai.blackbox_snapshots ADD CONSTRAINT DF_blackbox_snapshots_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_blackbox_snapshots_uuid UNIQUE (uuid);
ALTER TABLE ai.routes ADD CONSTRAINT DF_routes_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_routes_uuid UNIQUE (uuid);
ALTER TABLE ai.place_memory ADD CONSTRAINT DF_place_memory_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_place_memory_uuid UNIQUE (uuid);
ALTER TABLE ai.landmark_matches ADD CONSTRAINT DF_landmark_matches_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_landmark_matches_uuid UNIQUE (uuid);
ALTER TABLE ai.device_status ADD CONSTRAINT DF_device_status_uuid DEFAULT (NEWID()) FOR uuid, CONSTRAINT UQ_device_status_uuid UNIQUE (uuid);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A4) location_logs: the localization fields
ALTER TABLE ai.location_logs ADD
    method   VARCHAR(15) NULL,
    valid    BIT         NULL,
    east_m   REAL        NULL,
    north_m  REAL        NULL,
    age_s    REAL        NULL,
    steps    INT         NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.location_logs ADD
    CONSTRAINT CK_loc_method CHECK (method IN ('gps', 'dead_reckoning', 'loop_closed')),
    CONSTRAINT CK_loc_lat    CHECK (lat BETWEEN -90 AND 90),
    CONSTRAINT CK_loc_lon    CHECK (lon BETWEEN -180 AND 180),
    CONSTRAINT CK_loc_acc    CHECK (accuracy_m >= 0),
    CONSTRAINT CK_loc_steps  CHECK (steps >= 0);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A5) emergencies: API names, dates instead of a stored status
ALTER TABLE ai.emergency_events ADD
    event_uid              VARCHAR(64)       NULL,
    device_id              INT               NULL,
    received_at            DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_ee_received DEFAULT (SYSDATETIMEOFFSET()),
    call_choice            VARCHAR(10)       NULL,
    confidence             REAL              NULL,
    accuracy_m             REAL              NULL,
    stationary_minutes     SMALLINT          NULL,
    extra_json             NVARCHAR(MAX)     NULL,
    dispatched_at          DATETIMEOFFSET(3) NULL,
    notified_is_estimate   BIT               NOT NULL CONSTRAINT DF_ee_notified_est DEFAULT (0),
    failed_at              DATETIMEOFFSET(3) NULL,
    cancelled_at           DATETIMEOFFSET(3) NULL,
    cancel_reason          VARCHAR(30)       NULL,
    resolve_reason         VARCHAR(30)       NULL;
ALTER TABLE ai.wellbeing_checks   ADD emergency_event_uid VARCHAR(64) NULL;
ALTER TABLE ai.blackbox_snapshots ADD emergency_event_uid VARCHAR(64) NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.emergency_events DROP CONSTRAINT CK_ee_trigger, CK_ee_status, CK_ee_cancel, DF_ee_status;

UPDATE ai.emergency_events SET event_uid = CONCAT('legacy-', event_id) WHERE event_uid IS NULL;
UPDATE ai.emergency_events
SET call_choice  = CASE trigger_type WHEN 'ambulance_button' THEN 'ambulance' ELSE 'caregiver' END,
    trigger_type = 'button'
WHERE trigger_type IN ('ambulance_button', 'contact_button');
UPDATE ai.emergency_events SET trigger_type = 'battery_critical' WHERE trigger_type = 'critical_battery';

-- the old stored status becomes dates
UPDATE ai.emergency_events
SET cancelled_at  = COALESCE(resolved_at, ts),
    cancel_reason = CASE cancel_method WHEN 'voice' THEN 'user_ok_voice' WHEN 'button' THEN 'user_ok_button' END,
    resolved_at   = NULL
WHERE status = 'cancelled';
UPDATE ai.emergency_events
SET dispatched_at = COALESCE(caregiver_notified_at, ts)
WHERE status IN ('notified', 'resolved') AND dispatched_at IS NULL;
UPDATE ai.emergency_events SET resolved_at = ts WHERE status = 'resolved' AND resolved_at IS NULL;

UPDATE w SET emergency_event_uid = e.event_uid
FROM ai.wellbeing_checks AS w JOIN ai.emergency_events AS e ON e.event_id = w.emergency_event_id;
UPDATE b SET emergency_event_uid = e.event_uid
FROM ai.blackbox_snapshots AS b JOIN ai.emergency_events AS e ON e.event_id = b.emergency_event_id;

-- the device of old emergencies, when the user has only one
UPDATE e SET device_id = d.device_id
FROM ai.emergency_events AS e
JOIN core.devices AS d ON d.user_id = e.user_id
WHERE (SELECT COUNT(*) FROM core.devices AS d2 WHERE d2.user_id = e.user_id) = 1;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.emergency_events DROP COLUMN status, cancel_method;
ALTER TABLE ai.emergency_events ALTER COLUMN event_uid VARCHAR(64) NOT NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
ALTER TABLE ai.emergency_events ADD
    status AS CAST(CASE
                 WHEN resolved_at           IS NOT NULL THEN 'resolved'
                 WHEN cancelled_at          IS NOT NULL THEN 'cancelled'
                 WHEN acknowledged_at       IS NOT NULL THEN 'acknowledged'
                 WHEN caregiver_notified_at IS NOT NULL THEN 'delivered'
                 WHEN failed_at             IS NOT NULL THEN 'failed'
                 WHEN dispatched_at         IS NOT NULL THEN 'dispatched'
                 ELSE 'triggered' END AS VARCHAR(12)),
    CONSTRAINT UQ_ee_uid UNIQUE (event_uid),
    CONSTRAINT FK_ee_device FOREIGN KEY (device_id) REFERENCES core.devices (device_id),
    CONSTRAINT CK_ee_uid     CHECK (LEN(event_uid) BETWEEN 8 AND 64 AND event_uid NOT LIKE '%[^A-Za-z0-9-]%'),
    CONSTRAINT CK_ee_trigger CHECK (trigger_type IN ('fall', 'button', 'wellbeing', 'battery_critical', 'sos_voice', 'geofence_exit')),
    CONSTRAINT CK_ee_call    CHECK (call_choice IN ('ambulance', 'police', 'fire', 'caregiver')),
    CONSTRAINT CK_ee_conf    CHECK (confidence BETWEEN 0 AND 1),
    CONSTRAINT CK_ee_lat     CHECK (lat BETWEEN -90 AND 90),
    CONSTRAINT CK_ee_lon     CHECK (lon BETWEEN -180 AND 180),
    CONSTRAINT CK_ee_still   CHECK (stationary_minutes >= 0),
    CONSTRAINT CK_ee_extra   CHECK (extra_json IS NULL OR ISJSON(extra_json) = 1),
    CONSTRAINT CK_ee_end     CHECK (cancelled_at IS NULL OR resolved_at IS NULL);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A6) landmark memory: owner, hazard class, map metres, similarity
ALTER TABLE ai.place_memory ADD
    user_id  INT         NULL,
    hazard   VARCHAR(30) NULL;
ALTER TABLE ai.landmark_matches ADD
    track_id    INT  NULL,
    similarity  REAL NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
UPDATE p SET user_id = r.user_id
FROM ai.place_memory AS p JOIN ai.routes AS r ON r.route_id = p.route_id;
UPDATE ai.place_memory SET hazard = 'step' WHERE place_type = 'stairs';
ALTER TABLE ai.place_memory DROP CONSTRAINT CK_place_type, CK_place_source;
ALTER TABLE ai.place_memory DROP COLUMN place_type;
ALTER TABLE ai.place_memory ALTER COLUMN position_source VARCHAR(15) NULL;
EXEC sp_rename N'ai.place_memory.rel_x_m', N'east_m', N'COLUMN';
EXEC sp_rename N'ai.place_memory.rel_y_m', N'north_m', N'COLUMN';

UPDATE ai.landmark_matches
SET similarity = CASE WHEN distance IS NULL THEN NULL
                      WHEN 1 - distance < 0 THEN 0
                      WHEN 1 - distance > 1 THEN 1
                      ELSE 1 - distance END;
ALTER TABLE ai.landmark_matches DROP COLUMN distance;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
UPDATE ai.place_memory SET position_source = 'dead_reckoning' WHERE position_source = 'vio';
ALTER TABLE ai.place_memory ADD
    CONSTRAINT FK_place_user FOREIGN KEY (user_id) REFERENCES core.users (user_id),
    CONSTRAINT CK_place_source CHECK (position_source IN ('gps', 'dead_reckoning', 'loop_closed'));
ALTER TABLE ai.landmark_matches ADD
    CONSTRAINT CK_lm_similarity CHECK (similarity BETWEEN 0 AND 1);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A7) upload batches
CREATE TABLE sync.batches (
    batch_id        UNIQUEIDENTIFIER  NOT NULL,
    device_id       INT               NOT NULL,
    first_received  DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_sb_first DEFAULT (SYSDATETIMEOFFSET()),
    last_received   DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_sb_last  DEFAULT (SYSDATETIMEOFFSET()),
    times_received  INT               NOT NULL CONSTRAINT DF_sb_times DEFAULT (1),
    rows_sent       INT               NOT NULL,
    rows_new        INT               NOT NULL,
    rows_duplicate  INT               NOT NULL,
    CONSTRAINT PK_sync_batches PRIMARY KEY (batch_id),
    CONSTRAINT FK_sb_device FOREIGN KEY (device_id)
        REFERENCES core.devices (device_id) ON DELETE CASCADE,
    CONSTRAINT CK_sb_rows CHECK (rows_sent BETWEEN 0 AND 500 AND rows_new + rows_duplicate = rows_sent)
);
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
-- A8) new indexes
CREATE INDEX IX_sessions_device     ON ai.sessions (device_id, started_at);
CREATE INDEX IX_ee_device           ON ai.emergency_events (device_id);
CREATE INDEX IX_place_user          ON ai.place_memory (user_id);
CREATE INDEX IX_sb_device           ON sync.batches (device_id, last_received);
CREATE INDEX IX_wb_event_uid        ON ai.wellbeing_checks (emergency_event_uid)   WHERE emergency_event_id IS NULL;
CREATE INDEX IX_bb_event_uid        ON ai.blackbox_snapshots (emergency_event_uid) WHERE emergency_event_id IS NULL;
GO

IF @@TRANCOUNT = 0 BEGIN RAISERROR(N'STOP: an earlier step failed, so the whole upgrade was rolled back. Nothing was changed. Send a screenshot of the first red error.', 16, 1); SET NOEXEC ON; END
COMMIT TRANSACTION;
PRINT N'PART A done: tables upgraded to v3.';
GO

-- =====================================================================
-- PART B: views, triggers and procedures (the same text as visionpath_sqlserver.sql v3.0)
-- =====================================================================
IF COL_LENGTH(N'ai.sessions', N'uuid') IS NULL
BEGIN
    RAISERROR(N'STOP: Part A did not finish, so Part B was skipped.', 16, 1);
    SET NOEXEC ON;
END
GO

-- =====================================================================
-- 2b) Views
-- =====================================================================

-- Every setting of a user in one row (core.users + core.user_settings).
-- The app and the Pi read this; NULL = use the device default.
-- settings_version goes up on every change; the Pi pulls again when it is
-- higher than the one it acknowledged (core.devices.settings_acked_version).
CREATE OR ALTER VIEW core.v_user_settings AS
SELECT u.user_id,
       l.code                   AS language_code,
       u.speech_rate,
       u.haptic_strength,
       u.walking_pace,
       u.height_cm,
       u.wellbeing_interval_min,
       u.quiet_hours_start,
       u.quiet_hours_end,
       u.location_sharing_paused,
       s.warning_distance_m,
       CAST(COALESCE(s.safe_zone_enabled, 0) AS BIT) AS safe_zone_enabled,
       s.safe_zone_lat,
       s.safe_zone_lon,
       s.safe_zone_radius_m,
       s.updated_at,
       s.updated_by,
       COALESCE(s.settings_version, 0) AS settings_version   -- 0 = no settings row yet
FROM core.users                AS u
LEFT JOIN core.languages       AS l ON l.language_id = u.language_id
LEFT JOIN core.user_settings   AS s ON s.user_id     = u.user_id;
GO

-- The last status of every device. minutes_ago = how old that reading is.
-- Rows arrive in batches, so "is it on right now" comes from Firebase, not from here.
CREATE OR ALTER VIEW ai.v_device_last_status AS
SELECT d.device_id,
       d.serial_number,
       d.user_id,
       s.ts                                        AS last_status_at,
       DATEDIFF(MINUTE, s.ts, SYSDATETIMEOFFSET()) AS minutes_ago,
       s.reason, s.internet, s.gps_fix, s.battery_pct, s.cpu_temp_c, s.throttled,
       s.disk_free_mb, s.camera_ok, s.ultrasonic_ok, s.detector_ok, s.boot_check, s.received_at,
       d.last_sync_at, d.settings_acked_version
FROM core.devices AS d
OUTER APPLY (
    SELECT TOP 1 x.ts, x.reason, x.internet, x.gps_fix, x.battery_pct, x.cpu_temp_c, x.throttled,
                 x.disk_free_mb, x.camera_ok, x.ultrasonic_ok, x.detector_ok, x.boot_check, x.received_at
    FROM ai.device_status AS x
    WHERE x.device_id = d.device_id
    ORDER BY x.ts DESC
) AS s;
GO

-- Every emergency with its status and how fast a caregiver was told (R7: within 30 s).
-- delivery_s is NULL until it was both dispatched and delivered.
CREATE OR ALTER VIEW ai.v_emergency_timeline AS
SELECT e.event_id, e.event_uid, e.user_id, e.device_id, e.trigger_type, e.call_choice, e.status,
       e.ts AS triggered_at, e.received_at, e.dispatched_at, e.caregiver_notified_at,
       e.notified_is_estimate, e.failed_at, e.acknowledged_at, e.cancelled_at, e.cancel_reason,
       e.resolved_at, e.resolve_reason,
       DATEDIFF(MILLISECOND, e.dispatched_at, e.caregiver_notified_at) / 1000.0 AS delivery_s,
       CAST(CASE WHEN e.dispatched_at IS NULL OR e.caregiver_notified_at IS NULL THEN NULL
                 WHEN DATEDIFF(MILLISECOND, e.dispatched_at, e.caregiver_notified_at) <= 30000 THEN 1
                 ELSE 0 END AS BIT) AS within_30s
FROM ai.emergency_events AS e;
GO

-- =====================================================================
-- 2c) settings_version goes up by itself
--     Any change to core.user_settings, or to a setting kept in core.users,
--     raises the version, so the Pi notices it on its next settings check.
-- =====================================================================
CREATE OR ALTER TRIGGER core.tr_user_settings_version ON core.user_settings
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF UPDATE(settings_version) RETURN;   -- set on purpose, or this trigger's own update
    UPDATE s SET settings_version = s.settings_version + 1
    FROM core.user_settings AS s
    JOIN inserted AS i ON i.user_id = s.user_id;
END;
GO

CREATE OR ALTER TRIGGER core.tr_users_settings_version ON core.users
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT (UPDATE(language_id) OR UPDATE(speech_rate) OR UPDATE(haptic_strength) OR UPDATE(walking_pace)
            OR UPDATE(height_cm) OR UPDATE(wellbeing_interval_min) OR UPDATE(quiet_hours_start)
            OR UPDATE(quiet_hours_end) OR UPDATE(location_sharing_paused))
        RETURN;
    UPDATE s SET settings_version = s.settings_version + 1, updated_at = SYSDATETIMEOFFSET()
    FROM core.user_settings AS s
    JOIN inserted AS i ON i.user_id = s.user_id;
    -- a user with no settings row yet gets one (version 1, higher than the view's 0)
    INSERT INTO core.user_settings (user_id)
    SELECT i.user_id FROM inserted AS i
    WHERE NOT EXISTS (SELECT 1 FROM core.user_settings AS s WHERE s.user_id = i.user_id);
END;
GO

-- =====================================================================
-- 4) Daily summary — builds one row per user for one Cairo day.
--    Run every night at 00:05 for "yesterday":
--      DECLARE @yesterday DATE = CAST(DATEADD(DAY, -1, SYSDATETIMEOFFSET() AT TIME ZONE 'Egypt Standard Time') AS DATE);
--      EXEC ai.usp_build_daily_summary @day = @yesterday;
--    Safe to run twice for the same day (it rebuilds that day).
--    Azure SQL Database has no SQL Agent: the backend calls this once a day,
--    and again for every past day that sync.usp_ingest_batch returns.
-- =====================================================================
CREATE OR ALTER PROCEDURE ai.usp_build_daily_summary
    @day DATE
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @from DATETIMEOFFSET(3) = CAST(@day AS DATETIME2) AT TIME ZONE 'Egypt Standard Time';
    DECLARE @to   DATETIMEOFFSET(3) = CAST(DATEADD(DAY, 1, @day) AS DATETIME2) AT TIME ZONE 'Egypt Standard Time';

    BEGIN TRANSACTION;

    DELETE FROM ai.daily_summary WHERE summary_date = @day;

    WITH ds AS (
        SELECT * FROM ai.sessions
        WHERE started_at >= @from AND started_at < @to
    )
    INSERT INTO ai.daily_summary
        (user_id, summary_date, sessions_count, active_minutes, distance_walked_m,
         obstacles_detected, alerts_count, near_misses, emergencies_count,
         emergencies_cancelled, wellbeing_checks, wellbeing_escalations,
         faults_count, min_battery_pct, last_lat, last_lon)
    SELECT
        u.user_id,
        @day,
        (SELECT COUNT(*) FROM ds WHERE ds.user_id = u.user_id),
        (SELECT SUM(DATEDIFF(MINUTE, ds.started_at, ds.ended_at)) FROM ds WHERE ds.user_id = u.user_id),
        (SELECT SUM(ds.distance_walked_m) FROM ds WHERE ds.user_id = u.user_id),
        (SELECT COUNT(*) FROM ai.obstacles o JOIN ds ON ds.session_id = o.session_id
            WHERE ds.user_id = u.user_id),
        (SELECT COUNT(*) FROM ai.alerts a JOIN ds ON ds.session_id = a.session_id
            WHERE ds.user_id = u.user_id),
        (SELECT COUNT(*) FROM ai.obstacles o JOIN ds ON ds.session_id = o.session_id
            WHERE ds.user_id = u.user_id AND o.ttc_s < 1.0),
        (SELECT COUNT(*) FROM ai.emergency_events e
            WHERE e.user_id = u.user_id AND e.ts >= @from AND e.ts < @to),
        (SELECT COUNT(*) FROM ai.emergency_events e
            WHERE e.user_id = u.user_id AND e.ts >= @from AND e.ts < @to AND e.status = 'cancelled'),
        (SELECT COUNT(*) FROM ai.wellbeing_checks w
            WHERE w.user_id = u.user_id AND w.started_at >= @from AND w.started_at < @to),
        (SELECT COUNT(*) FROM ai.wellbeing_checks w
            WHERE w.user_id = u.user_id AND w.started_at >= @from AND w.started_at < @to
              AND w.outcome = 'escalated'),
        (SELECT COUNT(*) FROM ai.faults f JOIN ds ON ds.session_id = f.session_id
            WHERE ds.user_id = u.user_id),
        (SELECT MIN(ds.end_battery_pct) FROM ds WHERE ds.user_id = u.user_id),
        last_loc.lat,
        last_loc.lon
    FROM core.users AS u
    OUTER APPLY (
        SELECT TOP 1 l.lat, l.lon
        FROM ai.location_logs l JOIN ds ON ds.session_id = l.session_id
        WHERE ds.user_id = u.user_id AND l.lat IS NOT NULL AND COALESCE(l.valid, 1) = 1
        ORDER BY l.ts DESC
    ) AS last_loc
    WHERE EXISTS (SELECT 1 FROM ds WHERE ds.user_id = u.user_id);

    COMMIT TRANSACTION;
END;
GO

-- =====================================================================
-- 5) Delete a user and ALL their data (right to withdraw)
--    Usage:  EXEC core.usp_delete_user_data @user_id = 5;
--    Note: delete the user's ChromaDB embeddings first (chroma_id in
--    ai.place_memory), because those rows are removed here.
-- =====================================================================
CREATE OR ALTER PROCEDURE core.usp_delete_user_data
    @user_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- rows that point at obstacles / faults / events with NO ACTION go first
        DELETE b FROM ai.blackbox_snapshots AS b
        JOIN ai.sessions AS s ON s.session_id = b.session_id
        WHERE s.user_id = @user_id;

        DELETE a FROM ai.alerts AS a
        JOIN ai.sessions AS s ON s.session_id = a.session_id
        WHERE s.user_id = @user_id;

        DELETE FROM ai.wellbeing_checks WHERE user_id = @user_id;

        -- device status written during their walks (the device itself stays)
        DELETE d FROM ai.device_status AS d
        JOIN ai.sessions AS s ON s.session_id = d.session_id
        WHERE s.user_id = @user_id;

        -- emergencies (call_attempts cascade)
        DELETE FROM ai.emergency_events WHERE user_id = @user_id;

        -- sessions (obstacles, faults, location_logs, performance_metrics, landmark_matches cascade)
        DELETE FROM ai.sessions WHERE user_id = @user_id;

        -- landmark memory (landmark_matches of these places cascade), then routes
        DELETE FROM ai.place_memory WHERE user_id = @user_id;
        DELETE FROM ai.routes WHERE user_id = @user_id;

        -- the user (emergency_contacts, user_caregivers, user_settings, daily_summary cascade; devices -> NULL)
        DELETE FROM core.users WHERE user_id = @user_id;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END;
GO

-- =====================================================================
-- 6) Devices: register, pairing code, pairing
--    Errors the backend turns into HTTP codes:
--      50400 -> 400 (bad input)   50404 -> 404 (unknown device)
--      50403 -> 403 (device not paired to a user yet)
--    Full list of procedures and parameters: database/API_PROCEDURES.md
-- =====================================================================

-- POST /devices/register {"serial_number"}: adds the device once; safe to call again.
CREATE OR ALTER PROCEDURE core.usp_register_device
    @serial_number VARCHAR(50),
    @hw_version    VARCHAR(20) = NULL,
    @fw_version    VARCHAR(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @serial_number IS NULL OR LEN(@serial_number) = 0
        THROW 50400, N'serial_number is required', 1;

    UPDATE core.devices
    SET hw_version = COALESCE(@hw_version, hw_version),
        fw_version = COALESCE(@fw_version, fw_version)
    WHERE serial_number = @serial_number;

    IF @@ROWCOUNT = 0
    BEGIN
        BEGIN TRY
            INSERT INTO core.devices (serial_number, hw_version, fw_version)
            VALUES (@serial_number, @hw_version, @fw_version);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() NOT IN (2627, 2601) THROW;   -- registered at the same moment by another call: fine
        END CATCH
    END

    SELECT device_id, serial_number, user_id,
           CAST(CASE WHEN user_id IS NULL THEN 0 ELSE 1 END AS BIT) AS paired
    FROM core.devices
    WHERE serial_number = @serial_number;
END;
GO

-- make_device_certs.py: save a new pairing code for a device (only its hash and salt).
-- @code_hash = SHA-256(@salt + the code as UTF-8 bytes). Resets the wrong-code counter.
CREATE OR ALTER PROCEDURE core.usp_save_pairing_code
    @serial_number VARCHAR(50),
    @code_hash     VARBINARY(32),
    @salt          VARBINARY(16)
AS
BEGIN
    SET NOCOUNT ON;
    IF @serial_number IS NULL OR LEN(@serial_number) = 0
        THROW 50400, N'serial_number is required', 1;
    IF DATALENGTH(@code_hash) <> 32 OR DATALENGTH(@salt) <> 16
        THROW 50400, N'code_hash must be 32 bytes (SHA-256) and salt 16 bytes', 1;

    IF NOT EXISTS (SELECT 1 FROM core.devices WHERE serial_number = @serial_number)
    BEGIN
        BEGIN TRY
            INSERT INTO core.devices (serial_number) VALUES (@serial_number);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() NOT IN (2627, 2601) THROW;
        END CATCH
    END

    UPDATE core.devices
    SET pairing_code_hash = @code_hash, pairing_salt = @salt, pairing_failed_attempts = 0
    WHERE serial_number = @serial_number;
END;
GO

-- The backend reads the salt, computes SHA-256(salt + typed code) and calls usp_pair_device.
CREATE OR ALTER PROCEDURE core.usp_get_pairing_salt
    @serial_number VARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT pairing_salt,
           CAST(CASE WHEN pairing_failed_attempts >= 5 THEN 1 ELSE 0 END AS BIT) AS locked
    FROM core.devices
    WHERE serial_number = @serial_number;    -- no row = unknown device; NULL salt = no code saved
END;
GO

-- Pair a device with a user. Returns one row: result =
--   paired / wrong_code / locked / no_code / unknown_device / unknown_user
-- 5 wrong codes lock pairing until usp_save_pairing_code saves a new code.
CREATE OR ALTER PROCEDURE core.usp_pair_device
    @serial_number VARCHAR(50),
    @code_hash     VARBINARY(32),
    @user_id       INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @device INT, @stored VARBINARY(32), @fails SMALLINT, @result VARCHAR(20);

    BEGIN TRY
    BEGIN TRANSACTION;

    SELECT @device = device_id, @stored = pairing_code_hash, @fails = pairing_failed_attempts
    FROM core.devices WITH (UPDLOCK, HOLDLOCK)
    WHERE serial_number = @serial_number;

    IF @device IS NULL
        SET @result = 'unknown_device';
    ELSE IF NOT EXISTS (SELECT 1 FROM core.users WHERE user_id = @user_id)
        SET @result = 'unknown_user';
    ELSE IF @stored IS NULL
        SET @result = 'no_code';
    ELSE IF @fails >= 5
        SET @result = 'locked';
    ELSE IF @code_hash = @stored
    BEGIN
        UPDATE core.devices
        SET user_id = @user_id, paired_at = SYSDATETIMEOFFSET(),
            pairing_code_hash = NULL, pairing_salt = NULL, pairing_failed_attempts = 0
        WHERE device_id = @device;
        SET @fails = 0;
        SET @result = 'paired';
    END
    ELSE
    BEGIN
        SET @fails = @fails + 1;
        UPDATE core.devices SET pairing_failed_attempts = @fails WHERE device_id = @device;
        SET @result = CASE WHEN @fails >= 5 THEN 'locked' ELSE 'wrong_code' END;
    END

    COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    SELECT @result AS result, @device AS device_id,
           CASE WHEN @device IS NULL THEN NULL ELSE 5 - COALESCE(@fails, 0) END AS attempts_left;
END;
GO

-- =====================================================================
-- 7) Settings for the Pi
--    GET  /devices/{serial}/settings     -> core.usp_get_device_settings
--    POST /devices/{serial}/settings/ack -> core.usp_ack_device_settings
-- =====================================================================

-- The device's user settings: the columns of core.v_user_settings (settings_version included).
-- No row = the device is unknown or not paired yet.
CREATE OR ALTER PROCEDURE core.usp_get_device_settings
    @serial_number VARCHAR(50)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT v.*
    FROM core.devices AS d
    JOIN core.v_user_settings AS v ON v.user_id = d.user_id
    WHERE d.serial_number = @serial_number;
END;
GO

CREATE OR ALTER PROCEDURE core.usp_ack_device_settings
    @serial_number    VARCHAR(50),
    @settings_version INT
AS
BEGIN
    SET NOCOUNT ON;
    IF @settings_version IS NULL OR @settings_version < 0
        THROW 50400, N'settings_version must be 0 or more', 1;

    UPDATE core.devices
    SET settings_acked_version = @settings_version, settings_acked_at = SYSDATETIMEOFFSET()
    WHERE serial_number = @serial_number;

    IF @@ROWCOUNT = 0
        THROW 50404, N'unknown device', 1;
END;
GO

-- =====================================================================
-- 8) Upload from the Pi: POST /devices/{serial}/sync
--    @batch = {"batch_id": "<uuid>",
--              "tables": {"sessions": [ {row}, ... ], "obstacles": [...], ...},
--              "counts": {"sessions": 1, "obstacles": 12, ...}}
--    Rows are matched by uuid: a new uuid is inserted (new), a known one is
--    updated with the Pi's latest values (duplicate). A row counts as
--    uploaded when new + duplicate = sent.
--    Parents are given by uuid (session_uuid, obstacle_uuid, ...) and must
--    belong to this device (or its user) and be uploaded before, or earlier
--    in the same batch. All or nothing: any error and nothing is saved.
--    Result 1: table_name, rows_new, rows_duplicate (one row per table sent)
--    Result 2: summary_day: past Cairo days whose daily summary should be
--              rebuilt (EXEC ai.usp_build_daily_summary @day = ...)
-- =====================================================================
CREATE OR ALTER PROCEDURE sync.usp_ingest_batch
    @serial_number VARCHAR(50),
    @batch         NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @device_id INT, @user_id INT, @batch_id UNIQUEIDENTIFIER, @rows_sent INT,
            @new INT, @dup INT, @owner INT;
    DECLARE @sent    TABLE (table_name NVARCHAR(50) PRIMARY KEY, json_type INT, rows_sent INT, rows_claimed INT);
    DECLARE @result  TABLE (table_name NVARCHAR(50) PRIMARY KEY, rows_new INT, rows_duplicate INT);
    DECLARE @touched TABLE (session_id BIGINT);

    /* ---- checks before anything is written ----------------------------
       (OPENJSON gives its key column in Latin1_General_BIN2: it is compared
        COLLATE DATABASE_DEFAULT, or SQL Server refuses the comparison) */
    SELECT @device_id = device_id, @user_id = user_id
    FROM core.devices WHERE serial_number = @serial_number;
    IF @device_id IS NULL
        THROW 50404, N'unknown device', 1;
    IF @user_id IS NULL
        THROW 50403, N'the device is not paired to a user yet', 1;
    IF @batch IS NULL OR ISJSON(@batch) <> 1
        THROW 50400, N'the batch is not valid JSON', 1;

    SET @batch_id = TRY_CAST(JSON_VALUE(@batch, '$.batch_id') AS UNIQUEIDENTIFIER);
    IF @batch_id IS NULL
        THROW 50400, N'batch_id is missing or is not a uuid', 1;
    SELECT @owner = device_id FROM sync.batches WHERE batch_id = @batch_id;
    IF @owner IS NOT NULL AND @owner <> @device_id
        THROW 50400, N'batch_id belongs to another device', 1;

    INSERT INTO @sent (table_name, json_type, rows_sent)
    SELECT t.[key] COLLATE DATABASE_DEFAULT, t.[type], n.rows_sent
    FROM OPENJSON(@batch, '$.tables') AS t
    OUTER APPLY (SELECT COUNT(*) AS rows_sent
                 FROM OPENJSON(CASE WHEN t.[type] = 4 THEN t.[value] END)) AS n;   -- 4 = array

    IF NOT EXISTS (SELECT 1 FROM @sent)
        THROW 50400, N'the batch has no tables', 1;
    IF EXISTS (SELECT 1 FROM @sent WHERE table_name NOT IN
               (N'sessions', N'routes', N'place_memory', N'faults', N'obstacles', N'alerts', N'location_logs',
                N'wellbeing_checks', N'blackbox_snapshots', N'landmark_matches', N'device_status'))
        THROW 50400, N'the batch has a table that is not uploaded (allowed: sessions, routes, place_memory, faults, obstacles, alerts, location_logs, wellbeing_checks, blackbox_snapshots, landmark_matches, device_status)', 1;
    IF EXISTS (SELECT 1 FROM @sent WHERE json_type <> 4)
        THROW 50400, N'every table in the batch must be a JSON array of rows', 1;

    UPDATE x SET rows_claimed = TRY_CAST(c.[value] AS INT)
    FROM @sent AS x
    JOIN OPENJSON(@batch, '$.counts') AS c ON c.[key] COLLATE DATABASE_DEFAULT = x.table_name;
    IF EXISTS (SELECT 1 FROM @sent WHERE rows_claimed IS NULL OR rows_claimed <> rows_sent)
       OR EXISTS (SELECT 1 FROM OPENJSON(@batch, '$.counts') AS c
                  WHERE NOT EXISTS (SELECT 1 FROM @sent AS x WHERE x.table_name = c.[key] COLLATE DATABASE_DEFAULT))
        THROW 50400, N'counts do not match the rows sent: nothing was saved', 1;

    SELECT @rows_sent = SUM(rows_sent) FROM @sent;
    IF @rows_sent > 500
        THROW 50400, N'a batch can hold at most 500 rows', 1;

    BEGIN TRY
    BEGIN TRANSACTION;

    /* Parents first: sessions and routes, then the rows that point to them. */
    /* ---- sessions ---------------------------------------------------- */
    SELECT j.*
    INTO #in_sessions
    FROM OPENJSON(@batch, '$.tables.sessions')
    WITH (uuid              UNIQUEIDENTIFIER,
          started_at        DATETIMEOFFSET(3),
          monotonic_start_s FLOAT,
          ended_at          DATETIMEOFFSET(3),
          git_commit        VARCHAR(40),
          start_battery_pct SMALLINT,
          end_battery_pct   SMALLINT,
          distance_walked_m REAL,
          kind              VARCHAR(10),
          contract_version  VARCHAR(10),
          model_id          VARCHAR(60),
          clock_source      VARCHAR(10)) AS j;

    IF EXISTS (SELECT 1 FROM #in_sessions WHERE uuid IS NULL)
        THROW 50400, N'sessions: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_sessions GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'sessions: the same uuid is in the batch twice', 1;

    UPDATE t SET
        started_at        = r.started_at,
        monotonic_start_s = r.monotonic_start_s,
        ended_at          = r.ended_at,
        git_commit        = r.git_commit,
        start_battery_pct = r.start_battery_pct,
        end_battery_pct   = r.end_battery_pct,
        distance_walked_m = r.distance_walked_m,
        kind              = COALESCE(r.kind, 'live'),
        contract_version  = r.contract_version,
        model_id          = r.model_id,
        clock_source      = r.clock_source
    FROM ai.sessions AS t
    JOIN #in_sessions AS r ON r.uuid = t.uuid
    WHERE t.device_id = @device_id;
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.sessions (uuid, started_at, monotonic_start_s, ended_at, git_commit,
                             start_battery_pct, end_battery_pct, distance_walked_m, kind,
                             contract_version, model_id, clock_source, user_id, device_id)
    SELECT r.uuid, r.started_at, r.monotonic_start_s, r.ended_at, r.git_commit, r.start_battery_pct,
           r.end_battery_pct, r.distance_walked_m, COALESCE(r.kind, 'live'), r.contract_version,
           r.model_id, r.clock_source, @user_id, @device_id
    FROM #in_sessions AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.sessions AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'sessions', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT t.session_id FROM ai.sessions AS t JOIN #in_sessions AS r ON r.uuid = t.uuid;

    /* ---- routes ------------------------------------------------------ */
    SELECT j.*
    INTO #in_routes
    FROM OPENJSON(@batch, '$.tables.routes')
    WITH (uuid           UNIQUEIDENTIFIER,
          name           NVARCHAR(100),
          times_walked   INT,
          is_known       BIT,
          created_at     DATETIMEOFFSET(3),
          last_walked_at DATETIMEOFFSET(3)) AS j;

    IF EXISTS (SELECT 1 FROM #in_routes WHERE uuid IS NULL)
        THROW 50400, N'routes: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_routes GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'routes: the same uuid is in the batch twice', 1;

    UPDATE t SET
        name           = COALESCE(r.name, t.name),
        times_walked   = COALESCE(r.times_walked, t.times_walked),
        is_known       = COALESCE(r.is_known, t.is_known),
        created_at     = COALESCE(r.created_at, t.created_at),
        last_walked_at = r.last_walked_at
    FROM ai.routes AS t
    JOIN #in_routes AS r ON r.uuid = t.uuid
    WHERE t.user_id = @user_id;
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.routes (uuid, name, times_walked, is_known, created_at, last_walked_at, user_id)
    SELECT r.uuid, r.name, COALESCE(r.times_walked, 1), COALESCE(r.is_known, 0),
           COALESCE(r.created_at, SYSDATETIMEOFFSET()), r.last_walked_at, @user_id
    FROM #in_routes AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.routes AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'routes', @new, @dup);

    /* ---- place_memory ------------------------------------------------ */
    SELECT j.*, CAST(NULL AS INT) AS route_id
    INTO #in_place_memory
    FROM OPENJSON(@batch, '$.tables.place_memory')
    WITH (uuid            UNIQUEIDENTIFIER,
          route_uuid      UNIQUEIDENTIFIER,
          chroma_id       VARCHAR(64),
          hazard          VARCHAR(30),
          order_in_route  SMALLINT,
          position_source VARCHAR(15),
          lat             FLOAT,
          lon             FLOAT,
          east_m          REAL,
          north_m         REAL,
          times_matched   INT,
          first_seen      DATETIMEOFFSET(3),
          last_matched_at DATETIMEOFFSET(3)) AS j;

    IF EXISTS (SELECT 1 FROM #in_place_memory WHERE uuid IS NULL)
        THROW 50400, N'place_memory: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_place_memory GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'place_memory: the same uuid is in the batch twice', 1;
    UPDATE r SET route_id = p.route_id
    FROM #in_place_memory AS r
    JOIN ai.routes AS p ON p.uuid = r.route_uuid AND p.user_id = @user_id;
    IF EXISTS (SELECT 1 FROM #in_place_memory WHERE route_uuid IS NOT NULL AND route_id IS NULL)
        THROW 50400, N'place_memory: route_uuid points to a routes row that this device has not uploaded', 1;

    UPDATE t SET
        route_id        = r.route_id,
        chroma_id       = r.chroma_id,
        hazard          = r.hazard,
        order_in_route  = r.order_in_route,
        position_source = r.position_source,
        lat             = r.lat,
        lon             = r.lon,
        east_m          = r.east_m,
        north_m         = r.north_m,
        times_matched   = COALESCE(r.times_matched, t.times_matched),
        first_seen      = r.first_seen,
        last_matched_at = r.last_matched_at
    FROM ai.place_memory AS t
    JOIN #in_place_memory AS r ON r.uuid = t.uuid
    WHERE t.user_id = @user_id;
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.place_memory (uuid, route_id, chroma_id, hazard, order_in_route, position_source, lat,
                                 lon, east_m, north_m, times_matched, first_seen, last_matched_at,
                                 user_id)
    SELECT r.uuid, r.route_id, r.chroma_id, r.hazard, r.order_in_route, r.position_source, r.lat, r.lon,
           r.east_m, r.north_m, COALESCE(r.times_matched, 0), r.first_seen, r.last_matched_at, @user_id
    FROM #in_place_memory AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.place_memory AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'place_memory', @new, @dup);

    /* ---- faults ------------------------------------------------------ */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id
    INTO #in_faults
    FROM OPENJSON(@batch, '$.tables.faults')
    WITH (uuid          UNIQUEIDENTIFIER,
          session_uuid  UNIQUEIDENTIFIER,
          module        VARCHAR(20),
          fault_type    VARCHAR(25),
          detected_by   VARCHAR(15),
          detected_at   DATETIMEOFFSET(3),
          degraded_mode VARCHAR(30),
          user_notified VARCHAR(10),
          message       NVARCHAR(200),
          recovered_at  DATETIMEOFFSET(3)) AS j;

    IF EXISTS (SELECT 1 FROM #in_faults WHERE uuid IS NULL)
        THROW 50400, N'faults: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_faults GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'faults: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_faults AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_faults WHERE session_id IS NULL)
        THROW 50400, N'faults: session_uuid points to a sessions row that this device has not uploaded', 1;

    UPDATE t SET
        session_id    = r.session_id,
        module        = r.module,
        fault_type    = r.fault_type,
        detected_by   = r.detected_by,
        detected_at   = r.detected_at,
        degraded_mode = r.degraded_mode,
        user_notified = r.user_notified,
        message       = r.message,
        recovered_at  = r.recovered_at
    FROM ai.faults AS t
    JOIN #in_faults AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.faults (uuid, session_id, module, fault_type, detected_by, detected_at, degraded_mode,
                           user_notified, message, recovered_at)
    SELECT r.uuid, r.session_id, r.module, r.fault_type, r.detected_by, r.detected_at, r.degraded_mode,
           r.user_notified, r.message, r.recovered_at
    FROM #in_faults AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.faults AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'faults', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_faults WHERE session_id IS NOT NULL;

    /* ---- obstacles --------------------------------------------------- */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id
    INTO #in_obstacles
    FROM OPENJSON(@batch, '$.tables.obstacles')
    WITH (uuid              UNIQUEIDENTIFIER,
          session_uuid      UNIQUEIDENTIFIER,
          track_id          INT,
          class             VARCHAR(30),
          confidence        REAL,
          source            VARCHAR(15),
          distance_m        REAL,
          direction         VARCHAR(10),
          height_level      VARCHAR(10),
          drop_height_band  VARCHAR(10),
          closing_speed_mps REAL,
          ttc_s             REAL,
          hazard_score      REAL,
          first_seen        DATETIMEOFFSET(3),
          last_seen         DATETIMEOFFSET(3),
          lat               FLOAT,
          lon               FLOAT) AS j;

    IF EXISTS (SELECT 1 FROM #in_obstacles WHERE uuid IS NULL)
        THROW 50400, N'obstacles: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_obstacles GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'obstacles: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_obstacles AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_obstacles WHERE session_id IS NULL)
        THROW 50400, N'obstacles: session_uuid points to a sessions row that this device has not uploaded', 1;

    UPDATE t SET
        session_id        = r.session_id,
        track_id          = r.track_id,
        class             = r.class,
        confidence        = r.confidence,
        source            = r.source,
        distance_m        = r.distance_m,
        direction         = r.direction,
        height_level      = r.height_level,
        drop_height_band  = r.drop_height_band,
        closing_speed_mps = r.closing_speed_mps,
        ttc_s             = r.ttc_s,
        hazard_score      = r.hazard_score,
        first_seen        = r.first_seen,
        last_seen         = r.last_seen,
        lat               = r.lat,
        lon               = r.lon
    FROM ai.obstacles AS t
    JOIN #in_obstacles AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.obstacles (uuid, session_id, track_id, class, confidence, source, distance_m,
                              direction, height_level, drop_height_band, closing_speed_mps, ttc_s,
                              hazard_score, first_seen, last_seen, lat, lon)
    SELECT r.uuid, r.session_id, r.track_id, r.class, r.confidence, r.source, r.distance_m, r.direction,
           r.height_level, r.drop_height_band, r.closing_speed_mps, r.ttc_s, r.hazard_score,
           r.first_seen, r.last_seen, r.lat, r.lon
    FROM #in_obstacles AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.obstacles AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'obstacles', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_obstacles WHERE session_id IS NOT NULL;

    /* ---- alerts ------------------------------------------------------ */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id, CAST(NULL AS BIGINT) AS obstacle_id, CAST(NULL AS BIGINT) AS fault_id
    INTO #in_alerts
    FROM OPENJSON(@batch, '$.tables.alerts')
    WITH (uuid           UNIQUEIDENTIFIER,
          session_uuid   UNIQUEIDENTIFIER,
          obstacle_uuid  UNIQUEIDENTIFIER,
          fault_uuid     UNIQUEIDENTIFIER,
          ts             DATETIMEOFFSET(3),
          alert_type     VARCHAR(20),
          reason_code    VARCHAR(40),
          channel        VARCHAR(10),
          direction      VARCHAR(10),
          priority       SMALLINT,
          message        NVARCHAR(MAX),
          e2e_latency_ms REAL) AS j;

    IF EXISTS (SELECT 1 FROM #in_alerts WHERE uuid IS NULL)
        THROW 50400, N'alerts: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_alerts GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'alerts: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_alerts AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_alerts WHERE session_id IS NULL)
        THROW 50400, N'alerts: session_uuid points to a sessions row that this device has not uploaded', 1;
    UPDATE r SET obstacle_id = p.obstacle_id
    FROM #in_alerts AS r
    JOIN ai.obstacles AS p ON p.uuid = r.obstacle_uuid AND EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = p.session_id AND s.device_id = @device_id);
    IF EXISTS (SELECT 1 FROM #in_alerts WHERE obstacle_uuid IS NOT NULL AND obstacle_id IS NULL)
        THROW 50400, N'alerts: obstacle_uuid points to a obstacles row that this device has not uploaded', 1;
    UPDATE r SET fault_id = p.fault_id
    FROM #in_alerts AS r
    JOIN ai.faults AS p ON p.uuid = r.fault_uuid AND EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = p.session_id AND s.device_id = @device_id);
    IF EXISTS (SELECT 1 FROM #in_alerts WHERE fault_uuid IS NOT NULL AND fault_id IS NULL)
        THROW 50400, N'alerts: fault_uuid points to a faults row that this device has not uploaded', 1;

    UPDATE t SET
        session_id     = r.session_id,
        obstacle_id    = r.obstacle_id,
        fault_id       = r.fault_id,
        ts             = r.ts,
        alert_type     = r.alert_type,
        reason_code    = r.reason_code,
        channel        = r.channel,
        direction      = r.direction,
        priority       = r.priority,
        message        = r.message,
        e2e_latency_ms = r.e2e_latency_ms
    FROM ai.alerts AS t
    JOIN #in_alerts AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.alerts (uuid, session_id, obstacle_id, fault_id, ts, alert_type, reason_code, channel,
                           direction, priority, message, e2e_latency_ms)
    SELECT r.uuid, r.session_id, r.obstacle_id, r.fault_id, r.ts, r.alert_type, r.reason_code, r.channel,
           r.direction, r.priority, r.message, r.e2e_latency_ms
    FROM #in_alerts AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.alerts AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'alerts', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_alerts WHERE session_id IS NOT NULL;

    /* ---- location_logs ----------------------------------------------- */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id
    INTO #in_location_logs
    FROM OPENJSON(@batch, '$.tables.location_logs')
    WITH (uuid         UNIQUEIDENTIFIER,
          session_uuid UNIQUEIDENTIFIER,
          ts           DATETIMEOFFSET(3),
          method       VARCHAR(15),
          valid        BIT,
          lat          FLOAT,
          lon          FLOAT,
          east_m       REAL,
          north_m      REAL,
          accuracy_m   REAL,
          age_s        REAL,
          steps        INT) AS j;

    IF EXISTS (SELECT 1 FROM #in_location_logs WHERE uuid IS NULL)
        THROW 50400, N'location_logs: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_location_logs GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'location_logs: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_location_logs AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_location_logs WHERE session_id IS NULL)
        THROW 50400, N'location_logs: session_uuid points to a sessions row that this device has not uploaded', 1;

    UPDATE t SET
        session_id = r.session_id,
        ts         = r.ts,
        method     = r.method,
        valid      = r.valid,
        lat        = r.lat,
        lon        = r.lon,
        east_m     = r.east_m,
        north_m    = r.north_m,
        accuracy_m = r.accuracy_m,
        age_s      = r.age_s,
        steps      = r.steps
    FROM ai.location_logs AS t
    JOIN #in_location_logs AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.location_logs (uuid, session_id, ts, method, valid, lat, lon, east_m, north_m,
                                  accuracy_m, age_s, steps)
    SELECT r.uuid, r.session_id, r.ts, r.method, r.valid, r.lat, r.lon, r.east_m, r.north_m,
           r.accuracy_m, r.age_s, r.steps
    FROM #in_location_logs AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.location_logs AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'location_logs', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_location_logs WHERE session_id IS NOT NULL;

    /* ---- wellbeing_checks -------------------------------------------- */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id, CAST(NULL AS BIGINT) AS emergency_event_id
    INTO #in_wellbeing_checks
    FROM OPENJSON(@batch, '$.tables.wellbeing_checks')
    WITH (uuid                UNIQUEIDENTIFIER,
          session_uuid        UNIQUEIDENTIFIER,
          emergency_event_uid VARCHAR(64),
          stationary_since    DATETIMEOFFSET(3),
          interval_min        SMALLINT,
          started_at          DATETIMEOFFSET(3),
          lat                 FLOAT,
          lon                 FLOAT,
          attempts            SMALLINT,
          outcome             VARCHAR(20),
          responded_at        DATETIMEOFFSET(3),
          notification_status VARCHAR(15),
          ended_at            DATETIMEOFFSET(3)) AS j;

    IF EXISTS (SELECT 1 FROM #in_wellbeing_checks WHERE uuid IS NULL)
        THROW 50400, N'wellbeing_checks: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_wellbeing_checks GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'wellbeing_checks: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_wellbeing_checks AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_wellbeing_checks WHERE session_uuid IS NOT NULL AND session_id IS NULL)
        THROW 50400, N'wellbeing_checks: session_uuid points to a sessions row that this device has not uploaded', 1;
    UPDATE r SET emergency_event_id = e.event_id
    FROM #in_wellbeing_checks AS r
    JOIN ai.emergency_events AS e ON e.event_uid = r.emergency_event_uid COLLATE DATABASE_DEFAULT AND e.user_id = @user_id;

    UPDATE t SET
        session_id          = r.session_id,
        emergency_event_id  = COALESCE(r.emergency_event_id, t.emergency_event_id),
        emergency_event_uid = r.emergency_event_uid,
        stationary_since    = r.stationary_since,
        interval_min        = r.interval_min,
        started_at          = r.started_at,
        lat                 = r.lat,
        lon                 = r.lon,
        attempts            = r.attempts,
        outcome             = r.outcome,
        responded_at        = r.responded_at,
        notification_status = r.notification_status,
        ended_at            = r.ended_at
    FROM ai.wellbeing_checks AS t
    JOIN #in_wellbeing_checks AS r ON r.uuid = t.uuid
    WHERE t.user_id = @user_id;
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.wellbeing_checks (uuid, session_id, emergency_event_id, emergency_event_uid,
                                     stationary_since, interval_min, started_at, lat, lon, attempts,
                                     outcome, responded_at, notification_status, ended_at, user_id)
    SELECT r.uuid, r.session_id, r.emergency_event_id, r.emergency_event_uid, r.stationary_since,
           r.interval_min, r.started_at, r.lat, r.lon, r.attempts, r.outcome, r.responded_at,
           r.notification_status, r.ended_at, @user_id
    FROM #in_wellbeing_checks AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.wellbeing_checks AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'wellbeing_checks', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_wellbeing_checks WHERE session_id IS NOT NULL;

    /* ---- blackbox_snapshots ------------------------------------------ */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id, CAST(NULL AS BIGINT) AS obstacle_id, CAST(NULL AS BIGINT) AS fault_id, CAST(NULL AS BIGINT) AS emergency_event_id
    INTO #in_blackbox_snapshots
    FROM OPENJSON(@batch, '$.tables.blackbox_snapshots')
    WITH (uuid                UNIQUEIDENTIFIER,
          session_uuid        UNIQUEIDENTIFIER,
          emergency_event_uid VARCHAR(64),
          obstacle_uuid       UNIQUEIDENTIFIER,
          fault_uuid          UNIQUEIDENTIFIER,
          ts                  DATETIMEOFFSET(3),
          trigger_type        VARCHAR(15),
          duration_s          SMALLINT,
          file_path           NVARCHAR(400),
          file_size_kb        INT) AS j;

    IF EXISTS (SELECT 1 FROM #in_blackbox_snapshots WHERE uuid IS NULL)
        THROW 50400, N'blackbox_snapshots: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_blackbox_snapshots GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'blackbox_snapshots: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_blackbox_snapshots AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_blackbox_snapshots WHERE session_id IS NULL)
        THROW 50400, N'blackbox_snapshots: session_uuid points to a sessions row that this device has not uploaded', 1;
    UPDATE r SET obstacle_id = p.obstacle_id
    FROM #in_blackbox_snapshots AS r
    JOIN ai.obstacles AS p ON p.uuid = r.obstacle_uuid AND EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = p.session_id AND s.device_id = @device_id);
    IF EXISTS (SELECT 1 FROM #in_blackbox_snapshots WHERE obstacle_uuid IS NOT NULL AND obstacle_id IS NULL)
        THROW 50400, N'blackbox_snapshots: obstacle_uuid points to a obstacles row that this device has not uploaded', 1;
    UPDATE r SET fault_id = p.fault_id
    FROM #in_blackbox_snapshots AS r
    JOIN ai.faults AS p ON p.uuid = r.fault_uuid AND EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = p.session_id AND s.device_id = @device_id);
    IF EXISTS (SELECT 1 FROM #in_blackbox_snapshots WHERE fault_uuid IS NOT NULL AND fault_id IS NULL)
        THROW 50400, N'blackbox_snapshots: fault_uuid points to a faults row that this device has not uploaded', 1;
    UPDATE r SET emergency_event_id = e.event_id
    FROM #in_blackbox_snapshots AS r
    JOIN ai.emergency_events AS e ON e.event_uid = r.emergency_event_uid COLLATE DATABASE_DEFAULT AND e.user_id = @user_id;

    UPDATE t SET
        session_id          = r.session_id,
        obstacle_id         = r.obstacle_id,
        fault_id            = r.fault_id,
        emergency_event_id  = COALESCE(r.emergency_event_id, t.emergency_event_id),
        emergency_event_uid = r.emergency_event_uid,
        ts                  = r.ts,
        trigger_type        = r.trigger_type,
        duration_s          = COALESCE(r.duration_s, t.duration_s),
        file_path           = r.file_path,
        file_size_kb        = r.file_size_kb
    FROM ai.blackbox_snapshots AS t
    JOIN #in_blackbox_snapshots AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.blackbox_snapshots (uuid, session_id, obstacle_id, fault_id, emergency_event_id,
                                       emergency_event_uid, ts, trigger_type, duration_s, file_path,
                                       file_size_kb)
    SELECT r.uuid, r.session_id, r.obstacle_id, r.fault_id, r.emergency_event_id, r.emergency_event_uid,
           r.ts, r.trigger_type, COALESCE(r.duration_s, 30), r.file_path, r.file_size_kb
    FROM #in_blackbox_snapshots AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.blackbox_snapshots AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'blackbox_snapshots', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_blackbox_snapshots WHERE session_id IS NOT NULL;

    /* ---- landmark_matches -------------------------------------------- */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id, CAST(NULL AS INT) AS place_id
    INTO #in_landmark_matches
    FROM OPENJSON(@batch, '$.tables.landmark_matches')
    WITH (uuid                 UNIQUEIDENTIFIER,
          session_uuid         UNIQUEIDENTIFIER,
          place_uuid           UNIQUEIDENTIFIER,
          ts                   DATETIMEOFFSET(3),
          track_id             INT,
          similarity           REAL,
          accepted             BIT,
          sent_to_loop_closure BIT,
          is_correct           BIT) AS j;

    IF EXISTS (SELECT 1 FROM #in_landmark_matches WHERE uuid IS NULL)
        THROW 50400, N'landmark_matches: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_landmark_matches GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'landmark_matches: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_landmark_matches AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_landmark_matches WHERE session_id IS NULL)
        THROW 50400, N'landmark_matches: session_uuid points to a sessions row that this device has not uploaded', 1;
    UPDATE r SET place_id = p.place_id
    FROM #in_landmark_matches AS r
    JOIN ai.place_memory AS p ON p.uuid = r.place_uuid AND p.user_id = @user_id;
    IF EXISTS (SELECT 1 FROM #in_landmark_matches WHERE place_id IS NULL)
        THROW 50400, N'landmark_matches: place_uuid points to a place_memory row that this device has not uploaded', 1;

    UPDATE t SET
        session_id           = r.session_id,
        place_id             = r.place_id,
        ts                   = r.ts,
        track_id             = r.track_id,
        similarity           = r.similarity,
        accepted             = r.accepted,
        sent_to_loop_closure = r.sent_to_loop_closure,
        is_correct           = COALESCE(r.is_correct, t.is_correct)
    FROM ai.landmark_matches AS t
    JOIN #in_landmark_matches AS r ON r.uuid = t.uuid
    WHERE EXISTS (SELECT 1 FROM ai.sessions AS s WHERE s.session_id = t.session_id AND s.device_id = @device_id);
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.landmark_matches (uuid, session_id, place_id, ts, track_id, similarity, accepted,
                                     sent_to_loop_closure, is_correct)
    SELECT r.uuid, r.session_id, r.place_id, r.ts, r.track_id, r.similarity, r.accepted,
           r.sent_to_loop_closure, r.is_correct
    FROM #in_landmark_matches AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.landmark_matches AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'landmark_matches', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_landmark_matches WHERE session_id IS NOT NULL;

    /* ---- device_status ----------------------------------------------- */
    SELECT j.*, CAST(NULL AS BIGINT) AS session_id
    INTO #in_device_status
    FROM OPENJSON(@batch, '$.tables.device_status')
    WITH (uuid          UNIQUEIDENTIFIER,
          session_uuid  UNIQUEIDENTIFIER,
          ts            DATETIMEOFFSET(3),
          reason        VARCHAR(5),
          internet      BIT,
          cpu_temp_c    REAL,
          throttled     BIT,
          disk_free_mb  REAL,
          camera_ok     BIT,
          ultrasonic_ok BIT,
          detector_ok   BIT,
          boot_check    VARCHAR(40),
          gps_fix       BIT,
          battery_pct   SMALLINT) AS j;

    IF EXISTS (SELECT 1 FROM #in_device_status WHERE uuid IS NULL)
        THROW 50400, N'device_status: every row needs a uuid', 1;
    IF EXISTS (SELECT uuid FROM #in_device_status GROUP BY uuid HAVING COUNT(*) > 1)
        THROW 50400, N'device_status: the same uuid is in the batch twice', 1;
    UPDATE r SET session_id = p.session_id
    FROM #in_device_status AS r
    JOIN ai.sessions AS p ON p.uuid = r.session_uuid AND p.device_id = @device_id;
    IF EXISTS (SELECT 1 FROM #in_device_status WHERE session_uuid IS NOT NULL AND session_id IS NULL)
        THROW 50400, N'device_status: session_uuid points to a sessions row that this device has not uploaded', 1;

    UPDATE t SET
        session_id    = r.session_id,
        ts            = r.ts,
        reason        = r.reason,
        internet      = r.internet,
        cpu_temp_c    = r.cpu_temp_c,
        throttled     = r.throttled,
        disk_free_mb  = r.disk_free_mb,
        camera_ok     = r.camera_ok,
        ultrasonic_ok = r.ultrasonic_ok,
        detector_ok   = r.detector_ok,
        boot_check    = r.boot_check,
        gps_fix       = r.gps_fix,
        battery_pct   = r.battery_pct
    FROM ai.device_status AS t
    JOIN #in_device_status AS r ON r.uuid = t.uuid
    WHERE t.device_id = @device_id;
    SET @dup = @@ROWCOUNT;

    INSERT INTO ai.device_status (uuid, session_id, ts, reason, internet, cpu_temp_c, throttled,
                                  disk_free_mb, camera_ok, ultrasonic_ok, detector_ok, boot_check,
                                  gps_fix, battery_pct, device_id)
    SELECT r.uuid, r.session_id, r.ts, r.reason, r.internet, r.cpu_temp_c, r.throttled, r.disk_free_mb,
           r.camera_ok, r.ultrasonic_ok, r.detector_ok, r.boot_check, r.gps_fix, r.battery_pct,
           @device_id
    FROM #in_device_status AS r
    WHERE NOT EXISTS (SELECT 1 FROM ai.device_status AS t WHERE t.uuid = r.uuid);
    SET @new = @@ROWCOUNT;
    INSERT INTO @result (table_name, rows_new, rows_duplicate) VALUES (N'device_status', @new, @dup);
    INSERT INTO @touched (session_id)
    SELECT DISTINCT session_id FROM #in_device_status WHERE session_id IS NOT NULL;

    /* ---- rows whose emergency reached the server after them ---------- */
    UPDATE w SET emergency_event_id = e.event_id
    FROM ai.wellbeing_checks AS w
    JOIN ai.emergency_events AS e ON e.event_uid = w.emergency_event_uid AND e.user_id = w.user_id
    WHERE w.emergency_event_id IS NULL AND w.emergency_event_uid IS NOT NULL;

    UPDATE b SET emergency_event_id = e.event_id
    FROM ai.blackbox_snapshots AS b
    JOIN ai.sessions AS s ON s.session_id = b.session_id
    JOIN ai.emergency_events AS e ON e.event_uid = b.emergency_event_uid AND e.user_id = s.user_id
    WHERE b.emergency_event_id IS NULL AND b.emergency_event_uid IS NOT NULL;

    /* ---- remember the batch ------------------------------------------- */
    SELECT @new = SUM(rows_new), @dup = SUM(rows_duplicate)
    FROM @result WHERE table_name IN (SELECT table_name FROM @sent);
    IF @new + @dup <> @rows_sent
        THROW 50400, N'rows that belong to another device or user were sent: nothing was saved', 1;

    UPDATE sync.batches
    SET last_received = SYSDATETIMEOFFSET(), times_received = times_received + 1,
        rows_sent = @rows_sent, rows_new = @new, rows_duplicate = @dup
    WHERE batch_id = @batch_id;
    IF @@ROWCOUNT = 0
        INSERT INTO sync.batches (batch_id, device_id, rows_sent, rows_new, rows_duplicate)
        VALUES (@batch_id, @device_id, @rows_sent, @new, @dup);

    UPDATE core.devices SET last_sync_at = SYSDATETIMEOFFSET() WHERE device_id = @device_id;

    COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;   -- all or nothing, and no open transaction left behind
        THROW;
    END CATCH

    /* ---- answer -------------------------------------------------------- */
    SELECT r.table_name, r.rows_new, r.rows_duplicate
    FROM @result AS r
    JOIN @sent AS x ON x.table_name = r.table_name
    ORDER BY r.table_name;

    SELECT DISTINCT CAST(s.started_at AT TIME ZONE 'Egypt Standard Time' AS DATE) AS summary_day
    FROM ai.sessions AS s
    WHERE s.session_id IN (SELECT session_id FROM @touched)
      AND CAST(s.started_at AT TIME ZONE 'Egypt Standard Time' AS DATE)
          < CAST(SYSDATETIMEOFFSET() AT TIME ZONE 'Egypt Standard Time' AS DATE)
    ORDER BY summary_day;
END;
GO


DECLARE @tables INT = (SELECT COUNT(*) FROM sys.tables AS t
                       WHERE SCHEMA_NAME(t.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @views  INT = (SELECT COUNT(*) FROM sys.views AS v
                       WHERE SCHEMA_NAME(v.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @procs  INT = (SELECT COUNT(*) FROM sys.procedures AS p
                       WHERE SCHEMA_NAME(p.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @trigs  INT = (SELECT COUNT(*) FROM sys.triggers AS t
                       WHERE t.parent_class = 1 AND OBJECT_SCHEMA_NAME(t.parent_id) = N'core');
IF @tables = 24 AND @views = 3 AND @procs = 9 AND @trigs = 2
    PRINT N'VisionPath upgraded to v3.0 (8 core + 15 ai + 1 sync tables, 3 views, 9 procedures, 2 triggers).';
ELSE
    RAISERROR(N'NOT COMPLETE: %d of 24 tables, %d of 3 views, %d of 9 procedures, %d of 2 triggers. Look at the first red error above.',
              16, 1, @tables, @views, @procs, @trigs);
GO

SET NOEXEC OFF;   -- back to normal (matters only if a check above stopped the file)
GO
