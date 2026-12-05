/* =====================================================================
   VisionPath — Full database script for Azure SQL Database and SQL Server (T-SQL)
   v2.2 (aligned with data contract 1.0.0)

   Schema 1: core -> people, accounts and settings (from the app)    8 tables
   Schema 2: ai   -> data produced by the wearable and the AI       15 tables
   + 2 views: core.v_user_settings, ai.v_device_last_status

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
DROP VIEW IF EXISTS core.v_user_settings, ai.v_device_last_status;
DROP PROCEDURE IF EXISTS core.usp_delete_user_data;
DROP PROCEDURE IF EXISTS ai.usp_build_daily_summary;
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

CREATE TABLE core.devices (
    device_id      INT IDENTITY(1,1) NOT NULL,
    user_id        INT               NULL,
    serial_number  VARCHAR(50)       NOT NULL,
    hw_version     VARCHAR(20)       NULL,
    fw_version     VARCHAR(20)       NULL,
    registered_at  DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_devices_registered DEFAULT (SYSDATETIMEOFFSET()),
    CONSTRAINT PK_devices PRIMARY KEY (device_id),
    CONSTRAINT UQ_devices_serial UNIQUE (serial_number),
    CONSTRAINT FK_devices_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE SET NULL  -- device can be reassigned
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
    CONSTRAINT PK_user_settings PRIMARY KEY (user_id),   -- one row per user
    CONSTRAINT FK_us_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id) ON DELETE CASCADE,
    CONSTRAINT FK_us_caregiver FOREIGN KEY (updated_by)
        REFERENCES core.caregivers (caregiver_id) ON DELETE SET NULL,
    CONSTRAINT CK_us_warning   CHECK (warning_distance_m BETWEEN 0.5 AND 5.0),
    CONSTRAINT CK_us_zone_lat  CHECK (safe_zone_lat BETWEEN -90 AND 90),
    CONSTRAINT CK_us_zone_lon  CHECK (safe_zone_lon BETWEEN -180 AND 180),
    CONSTRAINT CK_us_zone_r    CHECK (safe_zone_radius_m BETWEEN 50 AND 10000),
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
   ===================================================================== */

CREATE TABLE ai.sessions (
    session_id         BIGINT IDENTITY(1,1) NOT NULL,
    user_id            INT                  NOT NULL,
    started_at         DATETIMEOFFSET(3)    NOT NULL,  -- wall clock at start
    monotonic_start_s  FLOAT                NULL,      -- shared monotonic clock at the same moment
    ended_at           DATETIMEOFFSET(3)    NULL,      -- NULL while running
    git_commit         VARCHAR(40)          NULL,
    start_battery_pct  SMALLINT             NULL,
    end_battery_pct    SMALLINT             NULL,
    distance_walked_m  REAL                 NULL,
    CONSTRAINT PK_sessions PRIMARY KEY (session_id),
    CONSTRAINT FK_sessions_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT CK_sessions_times  CHECK (ended_at IS NULL OR ended_at >= started_at),
    CONSTRAINT CK_sessions_batt_s CHECK (start_battery_pct BETWEEN 0 AND 100),
    CONSTRAINT CK_sessions_batt_e CHECK (end_battery_pct   BETWEEN 0 AND 100)
);
GO

CREATE TABLE ai.obstacles (
    obstacle_id        BIGINT IDENTITY(1,1) NOT NULL,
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
    CONSTRAINT FK_faults_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT CK_faults_by       CHECK (detected_by IN ('watchdog', 'self_test', 'module')),
    CONSTRAINT CK_faults_notified CHECK (user_notified IN ('voice', 'haptic', 'none')),
    CONSTRAINT CK_faults_times    CHECK (recovered_at IS NULL OR recovered_at >= detected_at)
);
GO

CREATE TABLE ai.alerts (
    alert_id        BIGINT IDENTITY(1,1) NOT NULL,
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

CREATE TABLE ai.location_logs (
    log_id      BIGINT IDENTITY(1,1) NOT NULL,
    session_id  BIGINT               NOT NULL,
    ts          DATETIMEOFFSET(3)    NOT NULL,
    lat         FLOAT                NULL,
    lon         FLOAT                NULL,
    accuracy_m  REAL                 NULL,
    CONSTRAINT PK_location_logs PRIMARY KEY (log_id),
    CONSTRAINT FK_loc_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE
);
GO

CREATE TABLE ai.emergency_events (
    event_id               BIGINT IDENTITY(1,1) NOT NULL,
    user_id                INT                  NOT NULL,
    session_id             BIGINT               NULL,
    ts                     DATETIMEOFFSET(3)    NOT NULL,
    trigger_type           VARCHAR(20)          NULL,   -- ambulance_button / contact_button / fall / wellbeing / critical_battery
    severity               VARCHAR(10)          NULL,
    lat                    FLOAT                NULL,
    lon                    FLOAT                NULL,
    battery_pct            SMALLINT             NULL,
    status                 VARCHAR(20)          NOT NULL CONSTRAINT DF_ee_status DEFAULT ('pending'),
    cancel_method          VARCHAR(10)          NULL,   -- voice / button (NULL if not cancelled)
    caregiver_notified_at  DATETIMEOFFSET(3)    NULL,
    acknowledged_at        DATETIMEOFFSET(3)    NULL,   -- caregiver tapped "I've seen it"
    acknowledged_by        INT                  NULL,
    resolved_at            DATETIMEOFFSET(3)    NULL,
    CONSTRAINT PK_emergency_events PRIMARY KEY (event_id),
    CONSTRAINT FK_ee_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id),
    CONSTRAINT FK_ee_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id),
    CONSTRAINT FK_ee_ack_by FOREIGN KEY (acknowledged_by)
        REFERENCES core.caregivers (caregiver_id),
    CONSTRAINT CK_ee_trigger CHECK (trigger_type IN ('ambulance_button', 'contact_button', 'fall', 'wellbeing', 'critical_battery')),
    CONSTRAINT CK_ee_status  CHECK (status IN ('pending', 'notified', 'cancelled', 'resolved')),
    CONSTRAINT CK_ee_cancel  CHECK (cancel_method IN ('voice', 'button')),
    CONSTRAINT CK_ee_battery CHECK (battery_pct BETWEEN 0 AND 100)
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
    notification_status  VARCHAR(15)          NULL,   -- not_needed / queued / sent / acknowledged / failed
    ended_at             DATETIMEOFFSET(3)    NULL,
    CONSTRAINT PK_wellbeing_checks PRIMARY KEY (check_id),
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
    session_id          BIGINT               NOT NULL,
    ts                  DATETIMEOFFSET(3)    NOT NULL,
    trigger_type        VARCHAR(15)          NULL,   -- fall / near_miss / fault / manual
    duration_s          SMALLINT             NOT NULL CONSTRAINT DF_bb_duration DEFAULT (30),
    file_path           NVARCHAR(400)        NULL,   -- file stays on the Pi
    file_size_kb        INT                  NULL,
    emergency_event_id  BIGINT               NULL,   -- when trigger = fall
    obstacle_id         BIGINT               NULL,   -- when trigger = near_miss
    fault_id            BIGINT               NULL,   -- when trigger = fault
    CONSTRAINT PK_blackbox_snapshots PRIMARY KEY (snapshot_id),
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
    user_id         INT               NOT NULL,
    name            NVARCHAR(100)     NULL,   -- named later by user or caregiver
    times_walked    INT               NOT NULL CONSTRAINT DF_routes_walked DEFAULT (1),
    is_known        BIT               NOT NULL CONSTRAINT DF_routes_known  DEFAULT (0),
    created_at      DATETIMEOFFSET(3) NOT NULL CONSTRAINT DF_routes_created DEFAULT (SYSDATETIMEOFFSET()),
    last_walked_at  DATETIMEOFFSET(3) NULL,
    CONSTRAINT PK_routes PRIMARY KEY (route_id),
    CONSTRAINT FK_routes_user FOREIGN KEY (user_id)
        REFERENCES core.users (user_id)
);
GO

CREATE TABLE ai.place_memory (
    place_id         INT IDENTITY(1,1) NOT NULL,
    route_id         INT               NULL,
    chroma_id        VARCHAR(64)       NULL,   -- embedding stored in ChromaDB
    place_type       VARCHAR(20)       NULL,   -- door / stairs / corner / crossing
    order_in_route   SMALLINT          NULL,
    position_source  VARCHAR(5)        NULL,   -- gps (outdoors) / vio (indoors)
    lat              FLOAT             NULL,   -- when position_source = gps
    lon              FLOAT             NULL,
    rel_x_m          REAL              NULL,   -- when position_source = vio: metres from the route anchor
    rel_y_m          REAL              NULL,
    times_matched    INT               NOT NULL CONSTRAINT DF_place_matched DEFAULT (0),
    first_seen       DATETIMEOFFSET(3) NULL,
    last_matched_at  DATETIMEOFFSET(3) NULL,
    CONSTRAINT PK_place_memory PRIMARY KEY (place_id),
    CONSTRAINT FK_place_route FOREIGN KEY (route_id)
        REFERENCES ai.routes (route_id) ON DELETE CASCADE,
    CONSTRAINT CK_place_type   CHECK (place_type IN ('door', 'stairs', 'corner', 'crossing')),
    CONSTRAINT CK_place_source CHECK (position_source IN ('gps', 'vio'))
);
GO

CREATE TABLE ai.landmark_matches (
    match_id              BIGINT IDENTITY(1,1) NOT NULL,
    session_id            BIGINT               NOT NULL,
    place_id              INT                  NOT NULL,
    ts                    DATETIMEOFFSET(3)    NOT NULL,
    distance              REAL                 NULL,   -- ChromaDB distance (smaller = more similar)
    accepted              BIT                  NULL,   -- below threshold and used
    sent_to_loop_closure  BIT                  NULL,
    is_correct            BIT                  NULL,   -- filled during evaluation (walk tests)
    CONSTRAINT PK_landmark_matches PRIMARY KEY (match_id),
    CONSTRAINT FK_lm_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE CASCADE,
    CONSTRAINT FK_lm_place FOREIGN KEY (place_id)
        REFERENCES ai.place_memory (place_id) ON DELETE CASCADE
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
    CONSTRAINT UQ_dst_device_ts UNIQUE (device_id, ts),
    CONSTRAINT FK_dst_device FOREIGN KEY (device_id)
        REFERENCES core.devices (device_id) ON DELETE CASCADE,
    CONSTRAINT FK_dst_session FOREIGN KEY (session_id)
        REFERENCES ai.sessions (session_id) ON DELETE SET NULL,
    CONSTRAINT CK_dst_reason  CHECK (reason IN ('start', 'every', 'end', 'now')),
    CONSTRAINT CK_dst_battery CHECK (battery_pct BETWEEN 0 AND 100)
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
GO

-- =====================================================================
-- 2b) Views
-- =====================================================================

-- Every setting of a user in one row (core.users + core.user_settings).
-- The app and the Pi read this; NULL = use the device default.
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
       s.updated_by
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
       s.disk_free_mb, s.camera_ok, s.ultrasonic_ok, s.detector_ok, s.boot_check, s.received_at
FROM core.devices AS d
OUTER APPLY (
    SELECT TOP 1 x.ts, x.reason, x.internet, x.gps_fix, x.battery_pct, x.cpu_temp_c, x.throttled,
                 x.disk_free_mb, x.camera_ok, x.ultrasonic_ok, x.detector_ok, x.boot_check, x.received_at
    FROM ai.device_status AS x
    WHERE x.device_id = d.device_id
    ORDER BY x.ts DESC
) AS s;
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
--    Azure SQL Database has no SQL Agent: the backend calls this once a day.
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
        WHERE ds.user_id = u.user_id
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

        -- routes (place_memory cascades)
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

PRINT 'VisionPath v2.2 database created successfully (8 core + 15 ai tables, 2 views).';
GO

SET NOEXEC OFF;   -- back to normal (matters only if the master check above stopped the file)
GO
