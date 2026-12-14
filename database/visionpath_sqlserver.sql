/* =====================================================================
   VisionPath — Full database script for Azure SQL Database and SQL Server (T-SQL)
   v3.0 (aligned with data contract 1.1.0)

   Schema 1: core -> people, accounts and settings (from the app)    8 tables
   Schema 2: ai   -> data produced by the wearable and the AI       15 tables
   Schema 3: sync -> upload batches from the Pi                      1 table
   + 3 views:  core.v_user_settings, ai.v_device_last_status, ai.v_emergency_timeline
   + 2 triggers that raise settings_version when a setting changes
   + 9 procedures (daily summary, delete user, upload, register, pairing,
     settings read / acknowledge) — see database/API_PROCEDURES.md

   New in v3 (upgrading a v2.2 database? run upgrade_v2_2_to_v3.sql instead):
     * every table the Pi uploads has a uuid (made on the Pi), so an upload
       that is sent twice cannot make duplicates
     * sync.usp_ingest_batch takes one upload batch (JSON) in one transaction
     * emergencies use the API names and a status computed from their dates
     * device pairing code (hash + salt + lock after 5 wrong tries)
     * settings_version, so the Pi knows when to pull the settings again
     * location_logs carry the localization fields (method, east/north, steps)

   This file does NOT create the database and has no USE line, because
   Azure SQL Database allows neither. It builds everything inside the
   database you are connected to:
     Azure:  create the database "VisionPath" in the Azure portal, connect
             to the server in SSMS, choose VisionPath in the database box
             at the top of the query window, then Execute (F5).
     Laptop: run  CREATE DATABASE VisionPath;  once in a new query,
             choose VisionPath in the database box, then Execute (F5).
   If the database box says master, the script stops and says so.

   Run it on an EMPTY database. To rebuild, uncomment the RESET block below.
   ===================================================================== */

-- =====================================================================
-- 0) Stop if this is not the VisionPath database
-- =====================================================================
DECLARE @db SYSNAME = DB_NAME();
IF @db IN (N'master', N'tempdb', N'model', N'msdb')
BEGIN
    RAISERROR(N'STOP: you are connected to the %s database. Choose VisionPath in the database box at the top of the query window, then run again. Nothing was created.', 16, 1, @db);
    SET NOEXEC ON;   -- the rest of the file is skipped (switched back on at the very end)
END
GO

-- =====================================================================
-- (Optional) RESET — uncomment ONLY to wipe everything and rebuild.
-- WARNING: this deletes all tables and all data.
-- =====================================================================
/*
DROP VIEW IF EXISTS core.v_user_settings, ai.v_device_last_status, ai.v_emergency_timeline;
DROP PROCEDURE IF EXISTS core.usp_delete_user_data, ai.usp_build_daily_summary, sync.usp_ingest_batch,
                         core.usp_register_device, core.usp_save_pairing_code, core.usp_get_pairing_salt,
                         core.usp_pair_device, core.usp_get_device_settings, core.usp_ack_device_settings;
DROP TABLE IF EXISTS sync.batches;
DROP TABLE IF EXISTS ai.device_status, ai.daily_summary, ai.landmark_matches, ai.place_memory, ai.routes,
                     ai.performance_metrics, ai.blackbox_snapshots, ai.call_attempts,
                     ai.wellbeing_checks, ai.alerts, ai.emergency_events, ai.faults,
                     ai.location_logs, ai.obstacles, ai.sessions;
DROP TABLE IF EXISTS core.user_settings, core.caregiver_devices, core.user_caregivers,
                     core.emergency_contacts, core.devices,
                     core.caregivers, core.users, core.languages;
GO
*/

-- =====================================================================
-- 1) Schemas
-- =====================================================================
IF SCHEMA_ID(N'core') IS NULL EXEC (N'CREATE SCHEMA core');
GO
IF SCHEMA_ID(N'ai') IS NULL EXEC (N'CREATE SCHEMA ai');
GO
IF SCHEMA_ID(N'sync') IS NULL EXEC (N'CREATE SCHEMA sync');
GO

/* =====================================================================
   SCHEMA 1: core
   ===================================================================== */

CREATE TABLE core.languages (
    language_id  INT IDENTITY(1,1) NOT NULL,
    code         VARCHAR(5)        NOT NULL,   -- 'ar-EG' / 'en'
    name         NVARCHAR(50)      NOT NULL,
    CONSTRAINT PK_languages PRIMARY KEY (language_id),
    CONSTRAINT UQ_languages_code UNIQUE (code)
);
GO

CREATE TABLE core.users (
    user_id                  INT IDENTITY(1,1) NOT NULL,
    full_name                NVARCHAR(100)     NOT NULL,
    phone                    VARCHAR(20)       NULL,
    date_of_birth            DATE              NULL,
    gender                   VARCHAR(10)       NULL,
    language_id              INT               NULL,
    vision_level             VARCHAR(20)       NULL,   -- total / partial
    location_sharing_paused  BIT               NOT NULL CONSTRAINT DF_users_loc_paused DEFAULT (0),
    -- first run setup
    height_cm                SMALLINT          NULL,
    walking_pace             VARCHAR(10)       NULL,   -- slow / normal / fast
    speech_rate              VARCHAR(10)       NULL,   -- slow / normal / fast
    haptic_strength          SMALLINT          NULL,   -- 1..5
    -- passive wellbeing check settings (set by the caregiver)
    wellbeing_interval_min   SMALLINT          NOT NULL CONSTRAINT DF_users_wb_interval DEFAULT (15),
    quiet_hours_start        TIME(0)           NULL,
    quiet_hours_end          TIME(0)           NULL,
    created_at               DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_users_created DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_users PRIMARY KEY (user_id),
    CONSTRAINT FK_users_language FOREIGN KEY (language_id)
        REFERENCES core.languages (language_id),
    CONSTRAINT CK_users_vision      CHECK (vision_level IN ('total', 'partial')),
    CONSTRAINT CK_users_height      CHECK (height_cm BETWEEN 100 AND 230),
    CONSTRAINT CK_users_pace        CHECK (walking_pace IN ('slow', 'normal', 'fast')),
    CONSTRAINT CK_users_speech      CHECK (speech_rate  IN ('slow', 'normal', 'fast')),
    CONSTRAINT CK_users_haptic      CHECK (haptic_strength BETWEEN 1 AND 5),
    CONSTRAINT CK_users_wb_interval CHECK (wellbeing_interval_min BETWEEN 10 AND 60),
    CONSTRAINT CK_users_quiet_hours CHECK ((quiet_hours_start IS NULL AND quiet_hours_end IS NULL)
                                        OR (quiet_hours_start IS NOT NULL AND quiet_hours_end IS NOT NULL))
);
GO

CREATE TABLE core.caregivers (
    caregiver_id   INT IDENTITY(1,1) NOT NULL,
    full_name      NVARCHAR(100)     NOT NULL,
    phone          VARCHAR(20)       NULL,
    email          VARCHAR(100)      NOT NULL,
    password_hash  VARCHAR(255)      NULL,     -- bcrypt; stays NULL if Firebase Auth is used
    language_id    INT               NULL,
    created_at     DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_caregivers_created DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_caregivers PRIMARY KEY (caregiver_id),
    CONSTRAINT UQ_caregivers_email UNIQUE (email),
    CONSTRAINT FK_caregivers_language FOREIGN KEY (language_id)
        REFERENCES core.languages (language_id)
);
GO

CREATE TABLE core.caregiver_devices (
    id            INT IDENTITY(1,1) NOT NULL,
    caregiver_id  INT               NOT NULL,
    platform      VARCHAR(10)       NULL,      -- android / ios
    CONSTRAINT PK_caregiver_devices PRIMARY KEY (id),
    CONSTRAINT FK_cgdev_caregiver FOREIGN KEY (caregiver_id)
        REFERENCES core.caregivers (caregiver_id) ON DELETE CASCADE,
    CONSTRAINT CK_cgdev_platform CHECK (platform IN ('android', 'ios'))
);
GO

CREATE TABLE core.user_caregivers (
    user_id                  INT          NOT NULL,
    caregiver_id             INT          NOT NULL,
    relationship             NVARCHAR(30) NULL,
    is_primary               BIT NOT NULL CONSTRAINT DF_uc_primary  DEFAULT (0),
    can_see_location         BIT NOT NULL CONSTRAINT DF_uc_location DEFAULT (1),
    can_see_battery          BIT NOT NULL CONSTRAINT DF_uc_battery  DEFAULT (1),
    can_see_daily_summary    BIT NOT NULL CONSTRAINT DF_uc_summary  DEFAULT (1),
    can_receive_emergencies  BIT NOT NULL CONSTRAINT DF_uc_emerg    DEFAULT (1),
    CONSTRAINT PK_user_caregivers PRIMARY KEY (user_id, caregiver_id),
    CONSTRAINT FK_uc_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE CASCADE,
    CONSTRAINT FK_uc_caregiver FOREIGN KEY (caregiver_id)
        REFERENCES core.caregivers (caregiver_id) ON DELETE CASCADE
);
GO

CREATE TABLE core.emergency_contacts (
    contact_id      INT IDENTITY(1,1) NOT NULL,
    user_id         INT               NOT NULL,
    name            NVARCHAR(100)     NOT NULL,
    phone           VARCHAR(20)       NOT NULL,
    relationship    NVARCHAR(30)      NULL,
    priority_order  SMALLINT          NOT NULL,  -- 1 = first in the menu
    is_ambulance    BIT               NOT NULL CONSTRAINT DF_ec_ambulance DEFAULT (0),
    CONSTRAINT PK_emergency_contacts PRIMARY KEY (contact_id),
    CONSTRAINT FK_ec_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE CASCADE,
    CONSTRAINT CK_ec_priority CHECK (priority_order >= 1)
);
GO

/* device_id in the API URL is serial_number; the backend maps it to device_id.
   Pairing: make_device_certs.py makes a 10 character code (printed as a QR) and
   stores only SHA-256(salt + code) and the salt. Pairing clears both.
   5 wrong codes lock pairing until a new code is saved. */
CREATE TABLE core.devices (
    device_id                INT IDENTITY(1,1) NOT NULL,
    user_id                  INT               NULL,
    serial_number            VARCHAR(50)       NOT NULL,
    hw_version               VARCHAR(20)       NULL,
    fw_version               VARCHAR(20)       NULL,
    registered_at            DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_devices_registered DEFAULT (SYSDATETIMEOFFSET()),
    pairing_code_hash        VARBINARY(32)     NULL,   -- SHA-256(salt + code as UTF-8)
    pairing_salt             VARBINARY(16)     NULL,   -- random, one per code
    pairing_failed_attempts  SMALLINT          NOT NULL CONSTRAINT DF_devices_pair_fails DEFAULT (0),
    paired_at                DATETIMEOFFSET(3) NULL,
    settings_acked_version   INT               NULL,   -- last settings_version the Pi confirmed
    settings_acked_at        DATETIMEOFFSET(3) NULL,
    last_sync_at             DATETIMEOFFSET(3) NULL,   -- last upload batch received
    CONSTRAINT PK_devices PRIMARY KEY (device_id),
    CONSTRAINT UQ_devices_serial UNIQUE (serial_number),
    CONSTRAINT FK_devices_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE SET NULL,  -- device can be reassigned
    CONSTRAINT CK_devices_pair_pair  CHECK ((pairing_code_hash IS NULL AND pairing_salt IS NULL)
                                         OR (pairing_code_hash IS NOT NULL AND pairing_salt IS NOT NULL)),
    CONSTRAINT CK_devices_pair_len   CHECK (pairing_code_hash IS NULL
                                         OR (DATALENGTH(pairing_code_hash) = 32 AND DATALENGTH(pairing_salt) = 16)),
    CONSTRAINT CK_devices_pair_fails CHECK (pairing_failed_attempts BETWEEN 0 AND 5)
);
GO

/* Settings changed from the app that core.users does not hold.
   The others stay in core.users (language, speech_rate, haptic_strength,
   wellbeing_interval_min, quiet hours). Read ALL settings in one go from
   the view core.v_user_settings. NULL = the device uses its own default.
   The backend sets updated_at / updated_by whenever it saves any setting. */
CREATE TABLE core.user_settings (
    user_id             INT               NOT NULL,
    warning_distance_m  DECIMAL(3,1)      NULL,   -- warn about obstacles closer than this (0.5 - 5.0 m)
    -- safe zone: one circle (centre + radius), assumed until the shape is confirmed
    safe_zone_enabled   BIT               NOT NULL CONSTRAINT DF_us_zone_enabled DEFAULT (0),
    safe_zone_lat       FLOAT             NULL,
    safe_zone_lon       FLOAT             NULL,
    safe_zone_radius_m  INT               NULL,   -- 50 - 10000 m
    updated_at          DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_us_updated DEFAULT (SYSDATETIMEOFFSET()),
    updated_by          INT               NULL,   -- caregiver who last changed a setting (NULL = user / setup)
    settings_version    INT               NOT NULL CONSTRAINT DF_us_version DEFAULT (1),  -- +1 on every change (triggers)
    CONSTRAINT PK_user_settings PRIMARY KEY (user_id),   -- one row per user
    CONSTRAINT FK_us_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE CASCADE,
    CONSTRAINT FK_us_caregiver FOREIGN KEY (updated_by)
        REFERENCES core.caregivers (caregiver_id) ON DELETE SET NULL,
    CONSTRAINT CK_us_warning   CHECK (warning_distance_m BETWEEN 0.5 AND 5.0),
    CONSTRAINT CK_us_zone_lat  CHECK (safe_zone_lat BETWEEN -90 AND 90),
    CONSTRAINT CK_us_zone_lon  CHECK (safe_zone_lon BETWEEN -180 AND 180),
    CONSTRAINT CK_us_zone_r    CHECK (safe_zone_radius_m BETWEEN 50 AND 10000),
    CONSTRAINT CK_us_version   CHECK (settings_version >= 1),
    CONSTRAINT CK_us_zone_full CHECK (safe_zone_enabled = 0
                                   OR (safe_zone_lat IS NOT NULL AND safe_zone_lon IS NOT NULL
                                       AND safe_zone_radius_m IS NOT NULL))
);
GO

/* =====================================================================
   SCHEMA 2: ai
   Rule used for foreign keys: only a parent -> child tree cascades
   (session -> its rows, route -> its places, event -> its attempts).
   Every other link is NO ACTION, because SQL Server rejects
   "multiple cascade paths". To delete a user and ALL their data,
   use core.usp_delete_user_data (bottom of this file).

   uuid: every row the Pi uploads is made with a uuid on the Pi. The
   upload (sync.usp_ingest_batch) matches rows by uuid, so sending the
   same row twice updates it instead of adding a copy. Rows made on the
   server get a NEWID() by default.
   ===================================================================== */

CREATE TABLE ai.sessions (
    session_id         BIGINT IDENTITY(1,1) NOT NULL,
    uuid               UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_sessions_uuid DEFAULT (NEWID()),
    user_id            INT                  NOT NULL,
    device_id          INT                  NULL,      -- the vest that recorded it
    kind               VARCHAR(10)          NOT NULL CONSTRAINT DF_sessions_kind DEFAULT ('live'),  -- live / replay / walk_test / boot_check
    contract_version   VARCHAR(10)          NULL,      -- data contract the Pi ran, e.g. 1.1.0
    model_id           VARCHAR(60)          NULL,      -- detection model, e.g. yolo11n-hazard-int8-v3
    clock_source       VARCHAR(10)          NULL,      -- ntp / rtc / unsynced: can the wall clock be trusted
    started_at         DATETIMEOFFSET(3)    NOT NULL,  -- wall clock at start
    monotonic_start_s  FLOAT                NULL,      -- shared monotonic clock at the same moment
    ended_at           DATETIMEOFFSET(3)    NULL,      -- NULL while running
    git_commit         VARCHAR(40)          NULL,
    start_battery_pct  SMALLINT             NULL,
    end_battery_pct    SMALLINT             NULL,
    distance_walked_m  REAL                 NULL,
    received_at        DATETIMEOFFSET(3)    NOT NULL CONSTRAINT DF_sessions_received DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_sessions PRIMARY KEY (session_id),
    CONSTRAINT UQ_sessions_uuid UNIQUE (uuid),
    CONSTRAINT FK_sessions_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT FK_sessions_device FOREIGN KEY (device_id)
        REFERENCES core.devices (device_id),
    CONSTRAINT CK_sessions_kind   CHECK (kind IN ('live', 'replay', 'walk_test', 'boot_check')),
    CONSTRAINT CK_sessions_clock  CHECK (clock_source IN ('ntp', 'rtc', 'unsynced')),
    CONSTRAINT CK_sessions_times  CHECK (ended_at IS NULL OR ended_at >= started_at),
    CONSTRAINT CK_sessions_batt_s CHECK (start_battery_pct BETWEEN 0 AND 100),
    CONSTRAINT CK_sessions_batt_e CHECK (end_battery_pct   BETWEEN 0 AND 100)
);
GO

CREATE TABLE ai.obstacles (
    obstacle_id        BIGINT IDENTITY(1,1) NOT NULL,
    uuid               UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_obstacles_uuid DEFAULT (NEWID()),
    session_id         BIGINT               NOT NULL,
    track_id           INT                  NULL,   -- ByteTrack ID within session
    class              VARCHAR(30)          NULL,   -- contract HazardClass: curb / step / pole / pedestrian / overhead / manhole / pothole / motorbike / tuktuk / hanging_cable / vehicle / drop / unknown_obstacle
    confidence         REAL                 NULL,
    source             VARCHAR(15)          NULL,   -- camera / depth / ultrasonic / fused
    distance_m         REAL                 NULL,
    direction          VARCHAR(10)          NULL,   -- left / ahead / right (data contract)
    height_level       VARCHAR(10)          NULL,   -- ground / body / head
    drop_height_band   VARCHAR(10)          NULL,   -- low / medium / high (curbs, steps, holes)
    closing_speed_mps  REAL                 NULL,
    ttc_s              REAL                 NULL,   -- time to collision
    hazard_score       REAL                 NULL,
    first_seen         DATETIMEOFFSET(3)    NULL,
    last_seen          DATETIMEOFFSET(3)    NULL,
    lat                FLOAT                NULL,
    lon                FLOAT                NULL,
    CONSTRAINT PK_obstacles PRIMARY KEY (obstacle_id),
    CONSTRAINT UQ_obstacles_uuid UNIQUE (uuid),
    CONSTRAINT FK_obstacles_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT CK_obstacles_conf   CHECK (confidence BETWEEN 0 AND 1),
    CONSTRAINT CK_obstacles_source CHECK (source IN ('camera', 'depth', 'ultrasonic', 'fused')),
    CONSTRAINT CK_obstacles_dir    CHECK (direction IN ('left', 'ahead', 'right')),
    CONSTRAINT CK_obstacles_height CHECK (height_level IN ('ground', 'body', 'head')),
    CONSTRAINT CK_obstacles_drop   CHECK (drop_height_band IN ('low', 'medium', 'high'))
);
GO

CREATE TABLE ai.faults (
    fault_id       BIGINT IDENTITY(1,1) NOT NULL,
    uuid           UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_faults_uuid DEFAULT (NEWID()),
    session_id     BIGINT               NOT NULL,
    module         VARCHAR(20)          NULL,   -- camera / ultrasonic / imu / gps / network / app / detector / battery
    fault_type     VARCHAR(25)          NULL,   -- heartbeat_lost / self_test_failed / no_internet / app_disconnected / throttling / undervoltage
    detected_by    VARCHAR(15)          NULL,   -- watchdog / self_test / module
    detected_at    DATETIMEOFFSET(3)    NOT NULL,
    degraded_mode  VARCHAR(30)          NULL,   -- e.g. ultrasonic_only
    user_notified  VARCHAR(10)          NULL,   -- voice / haptic / none
    message        NVARCHAR(200)        NULL,
    recovered_at   DATETIMEOFFSET(3)    NULL,
    CONSTRAINT PK_faults PRIMARY KEY (fault_id),
    CONSTRAINT UQ_faults_uuid UNIQUE (uuid),
    CONSTRAINT FK_faults_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT CK_faults_by       CHECK (detected_by IN ('watchdog', 'self_test', 'module')),
    CONSTRAINT CK_faults_notified CHECK (user_notified IN ('voice', 'haptic', 'none')),
    CONSTRAINT CK_faults_times    CHECK (recovered_at IS NULL OR recovered_at >= detected_at)
);
GO

CREATE TABLE ai.alerts (
    alert_id        BIGINT IDENTITY(1,1) NOT NULL,
    uuid            UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_alerts_uuid DEFAULT (NEWID()),
    session_id      BIGINT               NOT NULL,
    obstacle_id     BIGINT               NULL,   -- set when caused by an obstacle
    fault_id        BIGINT               NULL,   -- set when caused by a fault
    ts              DATETIMEOFFSET(3)    NOT NULL,
    alert_type      VARCHAR(20)          NULL,   -- obstacle / battery_low / system_fault / weather_degraded / fall
    reason_code     VARCHAR(40)          NULL,   -- contract ReasonCode, e.g. ttc_below_threshold
    channel         VARCHAR(10)          NULL,   -- voice / haptic / buzzer
    direction       VARCHAR(10)          NULL,
    priority        SMALLINT             NULL,   -- contract Priority.rank: 0 critical .. 4 info
    message         NVARCHAR(MAX)        NULL,
    e2e_latency_ms  REAL                 NULL,   -- target < 300 ms
    CONSTRAINT PK_alerts PRIMARY KEY (alert_id),
    CONSTRAINT UQ_alerts_uuid UNIQUE (uuid),
    CONSTRAINT FK_alerts_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT FK_alerts_obstacle FOREIGN KEY (obstacle_id)
        REFERENCES ai.obstacles (obstacle_id),
    CONSTRAINT FK_alerts_fault FOREIGN KEY (fault_id)
        REFERENCES ai.faults (fault_id),
    CONSTRAINT CK_alerts_type    CHECK (alert_type IN ('obstacle', 'battery_low', 'system_fault', 'weather_degraded', 'fall')),
    CONSTRAINT CK_alerts_channel CHECK (channel IN ('voice', 'haptic', 'buzzer')),
    CONSTRAINT CK_alerts_priority CHECK (priority BETWEEN 0 AND 4)
);
GO

/* The Pi keeps one row per second; it uploads one every 10 s, or sooner when
   the user moved more than 5 m. Live location goes to the app through the
   backend heartbeat every 30 s and is not stored here. */
CREATE TABLE ai.location_logs (
    log_id      BIGINT IDENTITY(1,1) NOT NULL,
    uuid        UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_location_logs_uuid DEFAULT (NEWID()),
    session_id  BIGINT               NOT NULL,
    ts          DATETIMEOFFSET(3)    NOT NULL,
    method      VARCHAR(15)          NULL,   -- contract LocationMethod: gps / dead_reckoning / loop_closed
    valid       BIT                  NULL,   -- 0 = localization had no usable position
    lat         FLOAT                NULL,
    lon         FLOAT                NULL,
    east_m      REAL                 NULL,   -- metres from the start / entrance anchor
    north_m     REAL                 NULL,
    accuracy_m  REAL                 NULL,
    age_s       REAL                 NULL,   -- how old the position was when logged
    steps       INT                  NULL,   -- steps since the walk started
    CONSTRAINT PK_location_logs PRIMARY KEY (log_id),
    CONSTRAINT UQ_location_logs_uuid UNIQUE (uuid),
    CONSTRAINT FK_loc_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT CK_loc_method CHECK (method IN ('gps', 'dead_reckoning', 'loop_closed')),
    CONSTRAINT CK_loc_lat    CHECK (lat BETWEEN -90 AND 90),
    CONSTRAINT CK_loc_lon    CHECK (lon BETWEEN -180 AND 180),
    CONSTRAINT CK_loc_acc    CHECK (accuracy_m >= 0),
    CONSTRAINT CK_loc_steps  CHECK (steps >= 0)
);
GO

/* One row per emergency. Written by the backend emergency API (not by the
   upload): event_uid is the contract event_id the Pi made, so every change
   (cancel, resolve, call choice) finds the same row.
   status is computed from the dates, so it can never disagree with them.
   R7 (caregiver told within 30 s) = dispatched_at -> caregiver_notified_at,
   see ai.v_emergency_timeline. All server times are UTC. */
CREATE TABLE ai.emergency_events (
    event_id               BIGINT IDENTITY(1,1) NOT NULL,
    event_uid              VARCHAR(64)          NOT NULL,   -- contract event_id, made on the Pi
    user_id                INT                  NOT NULL,
    device_id              INT                  NULL,
    session_id             BIGINT               NULL,
    ts                     DATETIMEOFFSET(3)    NOT NULL,   -- when it was triggered on the Pi
    received_at            DATETIMEOFFSET(3)    NOT NULL CONSTRAINT DF_ee_received DEFAULT (SYSDATETIMEOFFSET()),
    trigger_type           VARCHAR(20)          NULL,       -- contract EmergencyKind: fall / button / wellbeing / battery_critical / sos_voice / geofence_exit
    call_choice            VARCHAR(10)          NULL,       -- ambulance / police / fire / caregiver
    severity               VARCHAR(10)          NULL,
    confidence             REAL                 NULL,       -- 1.0 for button / voice; the detector's value for fall / geofence
    lat                    FLOAT                NULL,
    lon                    FLOAT                NULL,
    accuracy_m             REAL                 NULL,
    battery_pct            SMALLINT             NULL,
    stationary_minutes     SMALLINT             NULL,       -- wellbeing: how long the user was still
    extra_json             NVARCHAR(MAX)        NULL,       -- any other field from the Pi (e.g. hold_ms)
    dispatched_at          DATETIMEOFFSET(3)    NULL,       -- sent to caregivers (after the 30 s cancel window for a fall)
    caregiver_notified_at  DATETIMEOFFSET(3)    NULL,       -- reached a caregiver's phone
    notified_is_estimate   BIT                  NOT NULL CONSTRAINT DF_ee_notified_est DEFAULT (0),  -- 1 = Firebase receipt time, not the app's report
    failed_at              DATETIMEOFFSET(3)    NULL,       -- delivery failed (a later delivery still wins)
    acknowledged_at        DATETIMEOFFSET(3)    NULL,       -- caregiver tapped "I've seen it"
    acknowledged_by        INT                  NULL,
    cancelled_at           DATETIMEOFFSET(3)    NULL,
    cancel_reason          VARCHAR(30)          NULL,       -- user_ok_voice / user_ok_button
    resolved_at            DATETIMEOFFSET(3)    NULL,
    resolve_reason         VARCHAR(30)          NULL,       -- returned_to_safe_zone
    status AS CAST(CASE
                 WHEN resolved_at           IS NOT NULL THEN 'resolved'
                 WHEN cancelled_at          IS NOT NULL THEN 'cancelled'
                 WHEN acknowledged_at       IS NOT NULL THEN 'acknowledged'
                 WHEN caregiver_notified_at IS NOT NULL THEN 'delivered'
                 WHEN failed_at             IS NOT NULL THEN 'failed'
                 WHEN dispatched_at         IS NOT NULL THEN 'dispatched'
                 ELSE 'triggered' END AS VARCHAR(12)),
    CONSTRAINT PK_emergency_events PRIMARY KEY (event_id),
    CONSTRAINT UQ_ee_uid UNIQUE (event_uid),
    CONSTRAINT FK_ee_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT FK_ee_device FOREIGN KEY (device_id)
        REFERENCES core.devices (device_id),
    CONSTRAINT FK_ee_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id),
    CONSTRAINT FK_ee_ack_by FOREIGN KEY (acknowledged_by)
        REFERENCES core.caregivers (caregiver_id),
    CONSTRAINT CK_ee_uid     CHECK (LEN(event_uid) BETWEEN 8 AND 64 AND event_uid NOT LIKE '%[^A-Za-z0-9-]%'),
    CONSTRAINT CK_ee_trigger CHECK (trigger_type IN ('fall', 'button', 'wellbeing', 'battery_critical', 'sos_voice', 'geofence_exit')),
    CONSTRAINT CK_ee_call    CHECK (call_choice IN ('ambulance', 'police', 'fire', 'caregiver')),
    CONSTRAINT CK_ee_conf    CHECK (confidence BETWEEN 0 AND 1),
    CONSTRAINT CK_ee_lat     CHECK (lat BETWEEN -90 AND 90),
    CONSTRAINT CK_ee_lon     CHECK (lon BETWEEN -180 AND 180),
    CONSTRAINT CK_ee_battery CHECK (battery_pct BETWEEN 0 AND 100),
    CONSTRAINT CK_ee_still   CHECK (stationary_minutes >= 0),
    CONSTRAINT CK_ee_extra   CHECK (extra_json IS NULL OR ISJSON(extra_json) = 1),
    CONSTRAINT CK_ee_end     CHECK (cancelled_at IS NULL OR resolved_at IS NULL)  -- an emergency ends one way
);
GO

CREATE TABLE ai.call_attempts (
    attempt_id      BIGINT IDENTITY(1,1) NOT NULL,
    event_id        BIGINT               NOT NULL,
    caregiver_id    INT                  NULL,   -- push alarm sent to this caregiver
    attempt_order   SMALLINT             NULL,   -- 1 = first push, 2 = resend after 5 min, ...
    status          VARCHAR(15)          NOT NULL CONSTRAINT DF_ca_status DEFAULT ('pending'),
    failure_reason  NVARCHAR(100)        NULL,
    attempted_at    DATETIMEOFFSET(3)    NULL,
    completed_at    DATETIMEOFFSET(3)    NULL,
    CONSTRAINT PK_call_attempts PRIMARY KEY (attempt_id),
    CONSTRAINT FK_ca_event FOREIGN KEY (event_id)
        REFERENCES ai.emergency_events (event_id) ON DELETE CASCADE,
    CONSTRAINT FK_ca_caregiver FOREIGN KEY (caregiver_id)
        REFERENCES core.caregivers (caregiver_id),
    CONSTRAINT CK_ca_status CHECK (status IN ('pending', 'sent', 'acknowledged', 'failed'))
);
GO

CREATE TABLE ai.wellbeing_checks (
    check_id             BIGINT IDENTITY(1,1) NOT NULL,
    uuid                 UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_wellbeing_checks_uuid DEFAULT (NEWID()),
    user_id              INT                  NOT NULL,
    session_id           BIGINT               NULL,
    stationary_since     DATETIMEOFFSET(3)    NULL,
    interval_min         SMALLINT             NULL,   -- interval in force at the time
    started_at           DATETIMEOFFSET(3)    NOT NULL,  -- first prompt
    lat                  FLOAT                NULL,
    lon                  FLOAT                NULL,
    attempts             SMALLINT             NULL,   -- 1 or 2
    outcome              VARCHAR(20)          NULL,   -- okay_voice / okay_button / escalated / overridden_by_fall
    responded_at         DATETIMEOFFSET(3)    NULL,
    emergency_event_id   BIGINT               NULL,   -- set when escalated
    emergency_event_uid  VARCHAR(64)          NULL,   -- the contract event_id; the upload fills emergency_event_id from it
    notification_status  VARCHAR(15)          NULL,   -- not_needed / queued / sent / acknowledged / failed
    ended_at             DATETIMEOFFSET(3)    NULL,
    CONSTRAINT PK_wellbeing_checks PRIMARY KEY (check_id),
    CONSTRAINT UQ_wellbeing_checks_uuid UNIQUE (uuid),
    CONSTRAINT FK_wb_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT FK_wb_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT FK_wb_event FOREIGN KEY (emergency_event_id)
        REFERENCES ai.emergency_events (event_id),
    CONSTRAINT CK_wb_attempts CHECK (attempts BETWEEN 1 AND 2),
    CONSTRAINT CK_wb_outcome  CHECK (outcome IN ('okay_voice', 'okay_button', 'escalated', 'overridden_by_fall')),
    CONSTRAINT CK_wb_notif    CHECK (notification_status IN ('not_needed', 'queued', 'sent', 'acknowledged', 'failed'))
);
GO

CREATE TABLE ai.blackbox_snapshots (
    snapshot_id         BIGINT IDENTITY(1,1) NOT NULL,
    uuid                UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_blackbox_snapshots_uuid DEFAULT (NEWID()),
    session_id          BIGINT               NOT NULL,
    ts                  DATETIMEOFFSET(3)    NOT NULL,
    trigger_type        VARCHAR(15)          NULL,   -- fall / near_miss / fault / manual
    duration_s          SMALLINT             NOT NULL CONSTRAINT DF_bb_duration DEFAULT (30),
    file_path           NVARCHAR(400)        NULL,   -- file stays on the Pi
    file_size_kb        INT                  NULL,
    emergency_event_id  BIGINT               NULL,   -- when trigger = fall
    emergency_event_uid VARCHAR(64)          NULL,   -- the contract event_id; the upload fills emergency_event_id from it
    obstacle_id         BIGINT               NULL,   -- when trigger = near_miss
    fault_id            BIGINT               NULL,   -- when trigger = fault
    CONSTRAINT PK_blackbox_snapshots PRIMARY KEY (snapshot_id),
    CONSTRAINT UQ_blackbox_snapshots_uuid UNIQUE (uuid),
    CONSTRAINT FK_bb_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT FK_bb_event FOREIGN KEY (emergency_event_id)
        REFERENCES ai.emergency_events (event_id),
    CONSTRAINT FK_bb_obstacle FOREIGN KEY (obstacle_id)
        REFERENCES ai.obstacles (obstacle_id),
    CONSTRAINT FK_bb_fault FOREIGN KEY (fault_id)
        REFERENCES ai.faults (fault_id),
    CONSTRAINT CK_bb_trigger  CHECK (trigger_type IN ('fall', 'near_miss', 'fault', 'manual')),
    CONSTRAINT CK_bb_duration CHECK (duration_s > 0)
);
GO

CREATE TABLE ai.performance_metrics (
    metric_id   BIGINT IDENTITY(1,1) NOT NULL,
    session_id  BIGINT               NULL,
    ts          DATETIMEOFFSET(3)    NOT NULL,
    frame_id    BIGINT               NULL,
    module      VARCHAR(20)          NULL,   -- detector / fusion / tracker / hazard / alert / system
    metric      VARCHAR(30)          NULL,   -- latency_ms / fps / chip_temp_c / battery_pct / precision / recall
    stage       VARCHAR(20)          NULL,   -- capture / inference / e2e
    value       FLOAT                NOT NULL,
    unit        VARCHAR(10)          NULL,
    source      VARCHAR(10)          NULL,   -- live / replay / walk_test
    tags        NVARCHAR(MAX)        NULL,   -- JSON text
    CONSTRAINT PK_performance_metrics PRIMARY KEY (metric_id),
    CONSTRAINT FK_pm_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT CK_pm_source CHECK (source IN ('live', 'replay', 'walk_test')),
    CONSTRAINT CK_pm_tags   CHECK (tags IS NULL OR ISJSON(tags) = 1)
);
GO

CREATE TABLE ai.routes (
    route_id        INT IDENTITY(1,1) NOT NULL,
    uuid            UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_routes_uuid DEFAULT (NEWID()),
    user_id         INT               NOT NULL,
    name            NVARCHAR(100)     NULL,   -- named later by user or caregiver
    times_walked    INT               NOT NULL CONSTRAINT DF_routes_walked DEFAULT (1),
    is_known        BIT               NOT NULL CONSTRAINT DF_routes_known  DEFAULT (0),
    created_at      DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_routes_created DEFAULT (SYSDATETIMEOFFSET()),
    last_walked_at  DATETIMEOFFSET(3) NULL,
    CONSTRAINT PK_routes PRIMARY KEY (route_id),
    CONSTRAINT UQ_routes_uuid UNIQUE (uuid),
    CONSTRAINT FK_routes_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id)
);
GO

CREATE TABLE ai.place_memory (
    place_id         INT IDENTITY(1,1) NOT NULL,
    uuid             UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_place_memory_uuid DEFAULT (NEWID()),
    user_id          INT               NULL,   -- whose memory it is (a place may have no route yet)
    route_id         INT               NULL,
    chroma_id        VARCHAR(64)       NULL,   -- id of the fingerprint in the landmark store (simple or ChromaDB)
    hazard           VARCHAR(30)       NULL,   -- contract HazardClass of the landmark: curb / step / pole / ...
    order_in_route   SMALLINT          NULL,
    position_source  VARCHAR(15)       NULL,   -- contract LocationMethod: gps / dead_reckoning / loop_closed
    lat              FLOAT             NULL,
    lon              FLOAT             NULL,
    east_m           REAL              NULL,   -- localization map: metres from the start / entrance anchor
    north_m          REAL              NULL,
    times_matched    INT               NOT NULL CONSTRAINT DF_place_matched DEFAULT (0),
    first_seen       DATETIMEOFFSET(3) NULL,
    last_matched_at  DATETIMEOFFSET(3) NULL,
    CONSTRAINT PK_place_memory PRIMARY KEY (place_id),
    CONSTRAINT UQ_place_memory_uuid UNIQUE (uuid),
    CONSTRAINT FK_place_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT FK_place_route FOREIGN KEY (route_id)
        REFERENCES ai.routes (route_id) ON DELETE CASCADE,
    CONSTRAINT CK_place_source CHECK (position_source IN ('gps', 'dead_reckoning', 'loop_closed'))
);
GO

CREATE TABLE ai.landmark_matches (
    match_id              BIGINT IDENTITY(1,1) NOT NULL,
    uuid                  UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_landmark_matches_uuid DEFAULT (NEWID()),
    session_id            BIGINT               NOT NULL,
    place_id              INT                  NOT NULL,
    ts                    DATETIMEOFFSET(3)    NOT NULL,
    track_id              INT                  NULL,   -- the track that was recognised
    similarity            REAL                 NULL,   -- fingerprint similarity 0..1 (bigger = more alike)
    accepted              BIT                  NULL,   -- similar enough and used
    sent_to_loop_closure  BIT                  NULL,
    is_correct            BIT                  NULL,   -- filled during evaluation (walk tests)
    CONSTRAINT PK_landmark_matches PRIMARY KEY (match_id),
    CONSTRAINT UQ_landmark_matches_uuid UNIQUE (uuid),
    CONSTRAINT FK_lm_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT FK_lm_place FOREIGN KEY (place_id)
        REFERENCES ai.place_memory (place_id) ON DELETE CASCADE,
    CONSTRAINT CK_lm_similarity CHECK (similarity BETWEEN 0 AND 1)
);
GO

CREATE TABLE ai.daily_summary (
    summary_id             BIGINT IDENTITY(1,1) NOT NULL,
    user_id                INT                  NOT NULL,
    summary_date           DATE                 NOT NULL,   -- Cairo day
    sessions_count         SMALLINT             NULL,
    active_minutes         INT                  NULL,
    distance_walked_m      REAL                 NULL,
    obstacles_detected     INT                  NULL,
    alerts_count           INT                  NULL,
    near_misses            INT                  NULL,       -- ttc_s < 1 s
    emergencies_count      SMALLINT             NULL,
    emergencies_cancelled  SMALLINT             NULL,
    wellbeing_checks       SMALLINT             NULL,
    wellbeing_escalations  SMALLINT             NULL,
    faults_count           SMALLINT             NULL,
    min_battery_pct        SMALLINT             NULL,
    last_lat               FLOAT                NULL,
    last_lon               FLOAT                NULL,
    generated_at           DATETIMEOFFSET(3)    NOT NULL CONSTRAINT DF_ds_generated DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_daily_summary PRIMARY KEY (summary_id),
    CONSTRAINT UQ_daily_summary_user_day UNIQUE (user_id, summary_date),
    CONSTRAINT FK_ds_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE CASCADE
);
GO

/* Device status history, uploaded from the Pi (its device_status table).
   A row at the start of a walk, every [device_status] every_s, and at the end.
   UNIQUE (device_id, ts): the same row uploaded twice is refused, so a retry
   after a lost answer cannot make duplicates. NULL = not known on the device. */
CREATE TABLE ai.device_status (
    status_id      BIGINT IDENTITY(1,1) NOT NULL,
    uuid           UNIQUEIDENTIFIER     NOT NULL CONSTRAINT DF_device_status_uuid DEFAULT (NEWID()),
    device_id      INT                  NOT NULL,
    session_id     BIGINT               NULL,      -- the walk it was written in (NULL = outside a walk)
    ts             DATETIMEOFFSET(3)    NOT NULL,  -- when the Pi wrote it
    reason         VARCHAR(5)           NOT NULL,  -- start / every / end / now
    internet       BIT                  NULL,      -- the backend answered
    cpu_temp_c     REAL                 NULL,
    throttled      BIT                  NULL,      -- the Pi slowed itself down (heat / low voltage)
    disk_free_mb   REAL                 NULL,
    camera_ok      BIT                  NULL,      -- 1 sending / 0 stopped / NULL not seen
    ultrasonic_ok  BIT                  NULL,
    detector_ok    BIT                  NULL,
    boot_check     VARCHAR(40)          NULL,      -- PASS / FAIL / PASS (some devices not checked yet)
    gps_fix        BIT                  NULL,
    battery_pct    SMALLINT             NULL,
    received_at    DATETIMEOFFSET(3)    NOT NULL CONSTRAINT DF_dst_received DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_device_status PRIMARY KEY (status_id),
    CONSTRAINT UQ_device_status_uuid UNIQUE (uuid),
    CONSTRAINT UQ_dst_device_ts UNIQUE (device_id, ts),
    CONSTRAINT FK_dst_device FOREIGN KEY (device_id)
        REFERENCES core.devices (device_id) ON DELETE CASCADE,
    CONSTRAINT FK_dst_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE SET NULL,
    CONSTRAINT CK_dst_reason  CHECK (reason IN ('start', 'every', 'end', 'now')),
    CONSTRAINT CK_dst_battery CHECK (battery_pct BETWEEN 0 AND 100)
);
GO

/* =====================================================================
   SCHEMA 3: sync
   One row per upload batch (POST /devices/{serial}/sync). A batch sent
   again (same batch_id) is processed again: its rows are found by uuid
   and counted as duplicate, so nothing is doubled.
   ===================================================================== */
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

-- =====================================================================
-- 2) Indexes (SQL Server does NOT index foreign keys automatically)
-- =====================================================================
CREATE UNIQUE INDEX UX_place_memory_chroma ON ai.place_memory (chroma_id) WHERE chroma_id IS NOT NULL;

CREATE INDEX IX_users_language      ON core.users (language_id);
CREATE INDEX IX_caregivers_language ON core.caregivers (language_id);
CREATE INDEX IX_cgdev_caregiver     ON core.caregiver_devices (caregiver_id);
CREATE INDEX IX_uc_caregiver        ON core.user_caregivers (caregiver_id);
CREATE INDEX IX_ec_user             ON core.emergency_contacts (user_id, priority_order);
CREATE INDEX IX_devices_user        ON core.devices (user_id);

CREATE INDEX IX_sessions_user       ON ai.sessions (user_id, started_at);
CREATE INDEX IX_obstacles_session   ON ai.obstacles (session_id);
CREATE INDEX IX_faults_session      ON ai.faults (session_id, detected_at);
CREATE INDEX IX_alerts_session      ON ai.alerts (session_id, ts);
CREATE INDEX IX_alerts_obstacle     ON ai.alerts (obstacle_id);
CREATE INDEX IX_alerts_fault        ON ai.alerts (fault_id);
CREATE INDEX IX_loc_session         ON ai.location_logs (session_id, ts);
CREATE INDEX IX_ee_user             ON ai.emergency_events (user_id, ts);
CREATE INDEX IX_ee_session          ON ai.emergency_events (session_id);
CREATE INDEX IX_ee_ack_by           ON ai.emergency_events (acknowledged_by);
CREATE INDEX IX_ca_event            ON ai.call_attempts (event_id);
CREATE INDEX IX_ca_caregiver        ON ai.call_attempts (caregiver_id);
CREATE INDEX IX_wb_user             ON ai.wellbeing_checks (user_id, started_at);
CREATE INDEX IX_wb_session          ON ai.wellbeing_checks (session_id);
CREATE INDEX IX_wb_event            ON ai.wellbeing_checks (emergency_event_id);
CREATE INDEX IX_bb_session          ON ai.blackbox_snapshots (session_id);
CREATE INDEX IX_bb_event            ON ai.blackbox_snapshots (emergency_event_id);
CREATE INDEX IX_bb_obstacle         ON ai.blackbox_snapshots (obstacle_id);
CREATE INDEX IX_bb_fault            ON ai.blackbox_snapshots (fault_id);
CREATE INDEX IX_pm_metric           ON ai.performance_metrics (metric, module, ts);
CREATE INDEX IX_pm_session          ON ai.performance_metrics (session_id);
CREATE INDEX IX_routes_user         ON ai.routes (user_id);
CREATE INDEX IX_place_route         ON ai.place_memory (route_id);
CREATE INDEX IX_lm_session          ON ai.landmark_matches (session_id);
CREATE INDEX IX_lm_place            ON ai.landmark_matches (place_id);
CREATE INDEX IX_us_updated_by       ON core.user_settings (updated_by);
CREATE INDEX IX_dst_session         ON ai.device_status (session_id);
CREATE INDEX IX_sessions_device     ON ai.sessions (device_id, started_at);
CREATE INDEX IX_ee_device           ON ai.emergency_events (device_id);
CREATE INDEX IX_place_user          ON ai.place_memory (user_id);
CREATE INDEX IX_sb_device           ON sync.batches (device_id, last_received);
-- rows whose emergency arrived after them: the upload links them when it can
CREATE INDEX IX_wb_event_uid        ON ai.wellbeing_checks (emergency_event_uid)   WHERE emergency_event_id IS NULL;
CREATE INDEX IX_bb_event_uid        ON ai.blackbox_snapshots (emergency_event_uid) WHERE emergency_event_id IS NULL;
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
-- 3) Seed data
-- =====================================================================
INSERT INTO core.languages (code, name) VALUES
    ('ar-EG', N'عربي مصري'),
    ('en',    N'English');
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

-- =====================================================================
-- 9) Check that everything was made: an error above (red in the Messages
--    tab) does not stop the rest of the file, so count what is there.
-- =====================================================================
DECLARE @tables INT = (SELECT COUNT(*) FROM sys.tables AS t
                       WHERE SCHEMA_NAME(t.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @views  INT = (SELECT COUNT(*) FROM sys.views AS v
                       WHERE SCHEMA_NAME(v.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @procs  INT = (SELECT COUNT(*) FROM sys.procedures AS p
                       WHERE SCHEMA_NAME(p.schema_id) IN (N'core', N'ai', N'sync'));
DECLARE @trigs  INT = (SELECT COUNT(*) FROM sys.triggers AS t
                       WHERE t.parent_class = 1 AND OBJECT_SCHEMA_NAME(t.parent_id) = N'core');
IF @tables = 24 AND @views = 3 AND @procs = 9 AND @trigs = 2
    PRINT 'VisionPath v3.0 database created successfully (8 core + 15 ai + 1 sync tables, 3 views, 9 procedures, 2 triggers).';
ELSE
    RAISERROR(N'NOT COMPLETE: %d of 24 tables, %d of 3 views, %d of 9 procedures, %d of 2 triggers. Look at the first red error above.',
              16, 1, @tables, @views, @procs, @trigs);
GO

SET NOEXEC OFF;   -- back to normal (matters only if the master check above stopped the file)
GO
