/* =====================================================================
   VisionPath — TEST script for Azure SQL Database and SQL Server   v3.0
   Run this AFTER visionpath_sqlserver.sql (v3.0) — or upgrade_v2_2_to_v3.sql —
   has run successfully, in the same database (VisionPath, not master).
   Safe to run more than once (Part 0 removes the old test data first).

   Results tab  -> the SELECT tables (Parts 2, 4 and 5)
   Messages tab -> OK / FAIL lines (Parts 1, 3 and 5)
   ===================================================================== */
DECLARE @db SYSNAME = DB_NAME();
IF @db IN (N'master', N'tempdb', N'model', N'msdb')
BEGIN
    RAISERROR(N'STOP: you are connected to the %s database. Choose VisionPath in the database box at the top of the query window, then run again.', 16, 1, @db);
    SET NOEXEC ON;   -- the rest of the file is skipped (switched back on at the very end)
END
GO
SET NOCOUNT ON;

/* ---------------------------------------------------------------------
   PART 0: remove test data from any previous run
   --------------------------------------------------------------------- */
DECLARE @old INT = (SELECT TOP 1 user_id FROM core.users WHERE phone = '01000000001');
IF @old IS NOT NULL EXEC core.usp_delete_user_data @user_id = @old;
DELETE FROM core.caregivers WHERE email = 'caregiver.test@example.com';
DELETE FROM core.devices    WHERE serial_number IN ('VP-TEST-0001', 'VP-TEST-0002');

/* ---------------------------------------------------------------------
   PART 1: insert one full example in all 23 core / ai tables
   --------------------------------------------------------------------- */
DECLARE @ar  INT = (SELECT language_id FROM core.languages WHERE code = 'ar-EG');
DECLARE @now DATETIMEOFFSET(3) = SYSDATETIMEOFFSET();
DECLARE @start DATETIMEOFFSET(3) = DATEADD(MINUTE, -20, @now);

-- core: user (with first run setup and wellbeing settings)
INSERT INTO core.users (full_name, phone, date_of_birth, gender, language_id, vision_level,
                        height_cm, walking_pace, speech_rate, haptic_strength,
                        wellbeing_interval_min, quiet_hours_start, quiet_hours_end)
VALUES (N'مستخدم تجريبي', '01000000001', '1990-05-10', 'male', @ar, 'total',
        172, 'normal', 'normal', 3,
        15, '23:00', '07:00');
DECLARE @user INT = SCOPE_IDENTITY();

-- core: caregiver + phone + link
INSERT INTO core.caregivers (full_name, phone, email, language_id)
VALUES (N'مسؤول تجريبي', '01000000002', 'caregiver.test@example.com', @ar);
DECLARE @cg INT = SCOPE_IDENTITY();

INSERT INTO core.caregiver_devices (caregiver_id, platform) VALUES (@cg, 'android');

INSERT INTO core.user_caregivers (user_id, caregiver_id, relationship, is_primary)
VALUES (@user, @cg, N'أخت', 1);

-- core: emergency contacts + device
INSERT INTO core.emergency_contacts (user_id, name, phone, relationship, priority_order)
VALUES (@user, N'جهة اتصال أولى', '01000000003', N'أب', 1);
INSERT INTO core.emergency_contacts (user_id, name, phone, priority_order, is_ambulance)
VALUES (@user, N'الإسعاف', '123', 2, 1);

INSERT INTO core.devices (user_id, serial_number, hw_version, fw_version)
VALUES (@user, 'VP-TEST-0001', 'v1', '0.1.0');
DECLARE @device INT = SCOPE_IDENTITY();

-- core: the new settings (the others are in core.users above); safe zone = 300 m around home
INSERT INTO core.user_settings (user_id, warning_distance_m, safe_zone_enabled,
                                safe_zone_lat, safe_zone_lon, safe_zone_radius_m, updated_by)
VALUES (@user, 2.0, 1, 30.0440, 31.2350, 300, @cg);

-- ai: walk session (started 20 minutes ago)
INSERT INTO ai.sessions (user_id, device_id, kind, contract_version, clock_source, started_at,
                         monotonic_start_s, git_commit, start_battery_pct)
VALUES (@user, @device, 'live', '1.1.0', 'ntp', @start, 1234.567, 'abc1234', 95);
DECLARE @session BIGINT = SCOPE_IDENTITY();

-- ai: device status from the Pi: one row outside a walk (2 hours ago), then the walk's start and end
INSERT INTO ai.device_status (device_id, session_id, ts, reason, internet, cpu_temp_c, throttled, disk_free_mb,
                              camera_ok, ultrasonic_ok, detector_ok, boot_check, gps_fix, battery_pct)
VALUES (@device, NULL,     DATEADD(HOUR, -2, @now), 'now',   0, 45.0, 0, 21050, NULL, NULL, NULL,
        'PASS (some devices not checked yet)', NULL, NULL),
       (@device, @session, @start,                  'start', 1, 52.1, 0, 21000, 1, 1, 1, 'PASS', 1, 95),
       (@device, @session, @now,                    'end',   1, 61.4, 0, 20950, 1, 1, 1, 'PASS', 1, 88);

-- ai: an obstacle (near miss: ttc < 1 s)
INSERT INTO ai.obstacles (session_id, track_id, class, confidence, source, distance_m, direction,
                          height_level, closing_speed_mps, ttc_s, hazard_score, first_seen, last_seen, lat, lon)
VALUES (@session, 7, 'pole', 0.87, 'fused', 0.9, 'ahead',
        'body', 1.2, 0.8, 0.92, DATEADD(SECOND, -3, @now), @now, 30.0444, 31.2357);
DECLARE @obstacle BIGINT = SCOPE_IDENTITY();

-- ai: a camera fault that recovered after 40 s
INSERT INTO ai.faults (session_id, module, fault_type, detected_by, detected_at, degraded_mode,
                       user_notified, message, recovered_at)
VALUES (@session, 'camera', 'heartbeat_lost', 'watchdog', DATEADD(MINUTE, -10, @now), 'ultrasonic_only',
        'voice', N'لا توجد رسائل من الكاميرا لمدة 3 ثواني', DATEADD(SECOND, 40, DATEADD(MINUTE, -10, @now)));
DECLARE @fault BIGINT = SCOPE_IDENTITY();

-- ai: two alerts (one from the obstacle, one from the fault)
INSERT INTO ai.alerts (session_id, obstacle_id, ts, alert_type, reason_code, channel, direction,
                       priority, message, e2e_latency_ms)
VALUES (@session, @obstacle, @now, 'obstacle', 'POLE_AHEAD_1S', 'voice', 'ahead',
        1, N'عمود قدامك', 182.5);
INSERT INTO ai.alerts (session_id, fault_id, ts, alert_type, reason_code, channel, priority, message)
VALUES (@session, @fault, DATEADD(MINUTE, -10, @now), 'system_fault', 'CAMERA_DOWN', 'voice',
        2, N'الكاميرا وقفت، بكمل بحساسات المسافة');

-- ai: navigation logs (the last one is the last known location)
INSERT INTO ai.location_logs (session_id, ts, method, valid, lat, lon, east_m, north_m, accuracy_m, age_s, steps) VALUES
    (@session, DATEADD(MINUTE, -15, @now), 'gps',            1, 30.0440, 31.2350,  0.0,  0.0, 5, 0.4,   0),
    (@session, DATEADD(MINUTE, -5,  @now), 'dead_reckoning', 1, 30.0442, 31.2354, 38.6, 22.2, 9, 6.0, 640),
    (@session, @now,                       'gps',            1, 30.0444, 31.2357, 67.5, 44.4, 4, 0.3, 1105);

-- ai: emergency 1 = a fall the user cancelled by voice (inside the 30 s window)
INSERT INTO ai.emergency_events (event_uid, user_id, device_id, session_id, ts, trigger_type, severity,
                                 confidence, lat, lon, accuracy_m, battery_pct, cancelled_at, cancel_reason)
VALUES ('fall-test-0001', @user, @device, @session, DATEADD(MINUTE, -8, @now), 'fall', 'low',
        0.91, 30.0442, 31.2354, 9, 90, DATEADD(SECOND, 12, DATEADD(MINUTE, -8, @now)), 'user_ok_voice');
DECLARE @fall_event BIGINT = SCOPE_IDENTITY();

-- ai: emergency 2 = a wellbeing check with no answer: dispatched, on the phone 4.2 s later,
--     acknowledged on the 2nd push
INSERT INTO ai.emergency_events (event_uid, user_id, device_id, session_id, ts, trigger_type, confidence,
                                 lat, lon, battery_pct, stationary_minutes, extra_json,
                                 dispatched_at, caregiver_notified_at, acknowledged_at, acknowledged_by)
VALUES ('wb-test-0002', @user, @device, @session, DATEADD(MINUTE, -2, @now), 'wellbeing', 1.0,
        30.0444, 31.2357, 88, 19, N'{"attempts": 2}',
        DATEADD(MILLISECOND, -119200, @now), DATEADD(SECOND, -115, @now), DATEADD(SECOND, 200, @now), @cg);
DECLARE @wb_event BIGINT = SCOPE_IDENTITY();

-- ai: emergency 3 = the ambulance button (held 2.6 s), still waiting for delivery
INSERT INTO ai.emergency_events (event_uid, user_id, device_id, session_id, ts, trigger_type, call_choice,
                                 confidence, lat, lon, extra_json, dispatched_at)
VALUES ('btn-test-0003', @user, @device, @session, DATEADD(MINUTE, -1, @now), 'button', 'ambulance',
        1.0, 30.0444, 31.2357, N'{"hold_ms": 2600}', DATEADD(MINUTE, -1, @now));

INSERT INTO ai.call_attempts (event_id, caregiver_id, attempt_order, status, failure_reason, attempted_at, completed_at)
VALUES (@wb_event, @cg, 1, 'failed', N'مفيش تأكيد خلال 5 دقايق', DATEADD(SECOND, -115, @now), DATEADD(SECOND, 185, @now)),
       (@wb_event, @cg, 2, 'acknowledged', NULL, DATEADD(SECOND, 185, @now), DATEADD(SECOND, 200, @now));

-- ai: two wellbeing checks (one answered by voice, one escalated)
INSERT INTO ai.wellbeing_checks (user_id, session_id, stationary_since, interval_min, started_at, lat, lon,
                                 attempts, outcome, responded_at, notification_status, ended_at)
VALUES (@user, @session, DATEADD(MINUTE, -35, @now), 15, DATEADD(MINUTE, -19, @now), 30.0440, 31.2350,
        1, 'okay_voice', DATEADD(SECOND, 10, DATEADD(MINUTE, -19, @now)), 'not_needed',
        DATEADD(SECOND, 10, DATEADD(MINUTE, -19, @now)));
INSERT INTO ai.wellbeing_checks (user_id, session_id, stationary_since, interval_min, started_at, lat, lon,
                                 attempts, outcome, emergency_event_id, emergency_event_uid, notification_status, ended_at)
VALUES (@user, @session, DATEADD(MINUTE, -19, @now), 15, DATEADD(MINUTE, -4, @now), 30.0444, 31.2357,
        2, 'escalated', @wb_event, 'wb-test-0002', 'acknowledged', DATEADD(MINUTE, -2, @now));

-- ai: black box snapshots (one for the fall, one for the fault)
INSERT INTO ai.blackbox_snapshots (session_id, ts, trigger_type, file_path, file_size_kb, emergency_event_id)
VALUES (@session, DATEADD(MINUTE, -8, @now), 'fall', N'/data/blackbox/test_fall.bin', 2048, @fall_event);
INSERT INTO ai.blackbox_snapshots (session_id, ts, trigger_type, file_path, file_size_kb, fault_id)
VALUES (@session, DATEADD(MINUTE, -10, @now), 'fault', N'/data/blackbox/test_fault.bin', 1900, @fault);

-- ai: performance numbers
INSERT INTO ai.performance_metrics (session_id, ts, frame_id, module, metric, stage, value, unit, source, tags)
VALUES (@session, @now, 1001, 'detector', 'latency_ms',  'inference', 41.3,  'ms', 'live', '{"model":"INT8"}'),
       (@session, @now, 1001, 'alert',    'latency_ms',  'e2e',       182.5, 'ms', 'live', NULL),
       (@session, @now, NULL, 'system',   'chip_temp_c', NULL,        61.0,  'C',  'live', NULL);

-- ai: a known route, two landmarks (one by GPS, one by dead reckoning) and one match
INSERT INTO ai.routes (user_id, name, times_walked, is_known, last_walked_at)
VALUES (@user, N'البيت ← الكلية', 3, 1, @now);
DECLARE @route INT = SCOPE_IDENTITY();

INSERT INTO ai.place_memory (user_id, route_id, chroma_id, hazard, order_in_route, position_source, lat, lon, times_matched, first_seen)
VALUES (@user, @route, 'chroma-test-001', 'pole', 1, 'gps', 30.0450, 31.2360, 3, DATEADD(DAY, -2, @now));
DECLARE @place1 INT = SCOPE_IDENTITY();
INSERT INTO ai.place_memory (user_id, route_id, chroma_id, hazard, order_in_route, position_source, east_m, north_m, times_matched, first_seen)
VALUES (@user, @route, 'chroma-test-002', 'step', 2, 'dead_reckoning', 12.5, -3.0, 3, DATEADD(DAY, -2, @now));

INSERT INTO ai.landmark_matches (session_id, place_id, ts, track_id, similarity, accepted, sent_to_loop_closure, is_correct)
VALUES (@session, @place1, DATEADD(MINUTE, -12, @now), 7, 0.82, 1, 1, 1);

-- ai: end the session
UPDATE ai.sessions
SET ended_at = @now, end_battery_pct = 88, distance_walked_m = 950
WHERE session_id = @session;

-- ai: daily summary for the session's Cairo day
DECLARE @day DATE = CAST(@start AT TIME ZONE 'Egypt Standard Time' AS DATE);
EXEC ai.usp_build_daily_summary @day = @day;

PRINT N'PART 1 OK: sample data inserted in all 23 core / ai tables.';

/* ---------------------------------------------------------------------
   PART 2: read the data back through the relations
   --------------------------------------------------------------------- */

-- 2a) alert -> obstacle / fault -> session -> user
SELECT u.full_name, a.alert_type, a.reason_code, o.class, o.direction, o.ttc_s,
       f.module AS fault_module, f.degraded_mode, a.message
FROM ai.alerts         AS a
JOIN ai.sessions       AS s ON s.session_id  = a.session_id
JOIN core.users        AS u ON u.user_id     = s.user_id
LEFT JOIN ai.obstacles AS o ON o.obstacle_id = a.obstacle_id
LEFT JOIN ai.faults    AS f ON f.fault_id    = a.fault_id
WHERE u.user_id = @user
ORDER BY a.ts;

-- 2b) emergencies -> push attempts -> caregiver who acknowledged
--     expected status: fall cancelled, wellbeing acknowledged, button dispatched
SELECT e.event_uid, e.trigger_type, e.call_choice, e.status, e.cancel_reason, c.attempt_order,
       c.status AS push_status, c.failure_reason, cg.full_name AS caregiver,
       ack.full_name AS acknowledged_by
FROM ai.emergency_events   AS e
LEFT JOIN ai.call_attempts AS c   ON c.event_id      = e.event_id
LEFT JOIN core.caregivers  AS cg  ON cg.caregiver_id = c.caregiver_id
LEFT JOIN core.caregivers  AS ack ON ack.caregiver_id = e.acknowledged_by
WHERE e.user_id = @user
ORDER BY e.ts, c.attempt_order;

-- 2c) wellbeing checks -> escalation event
SELECT w.started_at, w.attempts, w.outcome, w.notification_status,
       e.trigger_type AS escalation_trigger, e.status AS escalation_status
FROM ai.wellbeing_checks       AS w
LEFT JOIN ai.emergency_events  AS e ON e.event_id = w.emergency_event_id
WHERE w.user_id = @user
ORDER BY w.started_at;

-- 2d) black box -> what caused it
SELECT b.trigger_type, b.file_path, e.trigger_type AS from_event, f.module AS from_fault
FROM ai.blackbox_snapshots    AS b
LEFT JOIN ai.emergency_events AS e ON e.event_id = b.emergency_event_id
LEFT JOIN ai.faults           AS f ON f.fault_id = b.fault_id
WHERE b.session_id = @session;

-- 2e) route -> places -> matches
SELECT r.name AS route, p.order_in_route, p.hazard, p.position_source,
       p.lat, p.east_m, COUNT(m.match_id) AS matches
FROM ai.routes                AS r
JOIN ai.place_memory          AS p ON p.route_id = r.route_id
LEFT JOIN ai.landmark_matches AS m ON m.place_id = p.place_id
WHERE r.user_id = @user
GROUP BY r.name, p.order_in_route, p.hazard, p.position_source, p.lat, p.east_m
ORDER BY p.order_in_route;

-- 2f) daily summary — expected: sessions 1, obstacles 1, alerts 2, near_misses 1,
--     emergencies 3, cancelled 1, wellbeing 2, escalations 1, faults 1, min battery 88,
--     last location 30.0444 / 31.2357
SELECT * FROM ai.daily_summary WHERE user_id = @user;

-- 2g) every setting of the user in one row — expected: ar-EG, speech normal, interval 15,
--     quiet 23:00 - 07:00, warning 2.0 m, safe zone on, 300 m around 30.0440 / 31.2350
SELECT * FROM core.v_user_settings WHERE user_id = @user;

-- 2j) R7: how fast a caregiver was told — expected: wellbeing 4.2 s within_30s 1;
--     the button has no delivery yet (NULL); the cancelled fall was never dispatched
SELECT event_uid, trigger_type, status, delivery_s, within_30s
FROM ai.v_emergency_timeline WHERE user_id = @user ORDER BY triggered_at;

-- 2h) device status history, newest first — expected 3 rows: end, start, now
SELECT d.serial_number, s.ts, s.reason, s.session_id, s.internet, s.cpu_temp_c,
       s.camera_ok, s.boot_check, s.gps_fix, s.battery_pct
FROM ai.device_status AS s
JOIN core.devices     AS d ON d.device_id = s.device_id
WHERE s.device_id = @device
ORDER BY s.ts DESC;

-- 2i) the last status of the device — expected: reason end, battery 88, minutes_ago 0
SELECT * FROM ai.v_device_last_status WHERE device_id = @device;

/* ---------------------------------------------------------------------
   PART 3: bad data MUST be rejected (every line should say OK)
   --------------------------------------------------------------------- */
BEGIN TRY
    INSERT INTO ai.obstacles (session_id, direction) VALUES (@session, 'center');
    PRINT N'FAIL: direction ''center'' was accepted';
END TRY
BEGIN CATCH PRINT N'OK: direction must be left / ahead / right'; END CATCH;

BEGIN TRY
    INSERT INTO ai.sessions (user_id, started_at, start_battery_pct) VALUES (@user, @now, 150);
    PRINT N'FAIL: battery 150% was accepted';
END TRY
BEGIN CATCH PRINT N'OK: battery 150% rejected'; END CATCH;

BEGIN TRY
    INSERT INTO ai.sessions (user_id, started_at) VALUES (999999, @now);
    PRINT N'FAIL: session for a user that does not exist was accepted';
END TRY
BEGIN CATCH PRINT N'OK: session for missing user rejected (foreign key works)'; END CATCH;

BEGIN TRY
    INSERT INTO core.caregivers (full_name, email) VALUES (N'مكرر', 'caregiver.test@example.com');
    PRINT N'FAIL: duplicate email was accepted';
END TRY
BEGIN CATCH PRINT N'OK: duplicate email rejected'; END CATCH;

BEGIN TRY
    INSERT INTO ai.performance_metrics (ts, value, tags) VALUES (@now, 1, 'not json');
    PRINT N'FAIL: invalid JSON in tags was accepted';
END TRY
BEGIN CATCH PRINT N'OK: invalid JSON rejected'; END CATCH;

BEGIN TRY
    INSERT INTO ai.obstacles (session_id, confidence) VALUES (@session, 1.7);
    PRINT N'FAIL: confidence 1.7 was accepted';
END TRY
BEGIN CATCH PRINT N'OK: confidence > 1 rejected'; END CATCH;

BEGIN TRY
    UPDATE core.users SET wellbeing_interval_min = 5 WHERE user_id = @user;
    PRINT N'FAIL: wellbeing interval 5 min was accepted';
END TRY
BEGIN CATCH PRINT N'OK: wellbeing interval must be 10 - 60 min'; END CATCH;

BEGIN TRY
    UPDATE ai.emergency_events SET trigger_type = 'ambulance_button' WHERE event_id = @fall_event;
    PRINT N'FAIL: the old name ambulance_button was accepted';
END TRY
BEGIN CATCH PRINT N'OK: emergency kinds use the API names (button, battery_critical, ...)'; END CATCH;

BEGIN TRY
    INSERT INTO ai.emergency_events (event_uid, user_id, ts) VALUES ('bad id!', @user, @now);
    PRINT N'FAIL: event id ''bad id!'' was accepted';
END TRY
BEGIN CATCH PRINT N'OK: event ids are 8 - 64 letters, digits or -'; END CATCH;

BEGIN TRY
    INSERT INTO ai.emergency_events (event_uid, user_id, ts) VALUES ('fall-test-0001', @user, @now);
    PRINT N'FAIL: the same event id was accepted twice';
END TRY
BEGIN CATCH PRINT N'OK: one row per event id'; END CATCH;

BEGIN TRY
    UPDATE ai.emergency_events SET resolved_at = @now WHERE event_id = @fall_event;
    PRINT N'FAIL: an emergency was both cancelled and resolved';
END TRY
BEGIN CATCH PRINT N'OK: an emergency is either cancelled or resolved'; END CATCH;

BEGIN TRY
    INSERT INTO ai.location_logs (session_id, ts, method) VALUES (@session, @now, 'wifi');
    PRINT N'FAIL: location method ''wifi'' was accepted';
END TRY
BEGIN CATCH PRINT N'OK: location method must be gps / dead_reckoning / loop_closed'; END CATCH;

BEGIN TRY
    INSERT INTO ai.daily_summary (user_id, summary_date) VALUES (@user, @day);
    PRINT N'FAIL: a second summary for the same day was accepted';
END TRY
BEGIN CATCH PRINT N'OK: one summary per user per day'; END CATCH;

BEGIN TRY
    INSERT INTO ai.place_memory (route_id, chroma_id) VALUES (@route, 'chroma-test-001');
    PRINT N'FAIL: duplicate chroma_id was accepted';
END TRY
BEGIN CATCH PRINT N'OK: duplicate chroma_id rejected'; END CATCH;

BEGIN TRY
    INSERT INTO ai.device_status (device_id, ts, reason) VALUES (@device, @now, 'end');
    PRINT N'FAIL: the same status row was uploaded twice';
END TRY
BEGIN CATCH PRINT N'OK: the same status row uploaded twice is rejected (no duplicates)'; END CATCH;

BEGIN TRY
    INSERT INTO ai.device_status (device_id, ts, reason) VALUES (@device, DATEADD(SECOND, 1, @now), 'hour');
    PRINT N'FAIL: status reason ''hour'' was accepted';
END TRY
BEGIN CATCH PRINT N'OK: status reason must be start / every / end / now'; END CATCH;

BEGIN TRY
    INSERT INTO ai.device_status (device_id, ts, reason, battery_pct) VALUES (@device, DATEADD(SECOND, 2, @now), 'now', 120);
    PRINT N'FAIL: device battery 120% was accepted';
END TRY
BEGIN CATCH PRINT N'OK: device battery 120% rejected'; END CATCH;

BEGIN TRY
    INSERT INTO core.user_settings (user_id) VALUES (@user);
    PRINT N'FAIL: a second settings row for the same user was accepted';
END TRY
BEGIN CATCH PRINT N'OK: one settings row per user'; END CATCH;

BEGIN TRY
    UPDATE core.user_settings SET warning_distance_m = 9 WHERE user_id = @user;
    PRINT N'FAIL: warning distance 9 m was accepted';
END TRY
BEGIN CATCH PRINT N'OK: warning distance must be 0.5 - 5 m'; END CATCH;

BEGIN TRY
    UPDATE core.user_settings SET safe_zone_lat = NULL WHERE user_id = @user;
    PRINT N'FAIL: a safe zone switched on without its centre was accepted';
END TRY
BEGIN CATCH PRINT N'OK: a safe zone that is on needs its centre and radius'; END CATCH;

PRINT N'PART 3 done.';
GO

/* ---------------------------------------------------------------------
   PART 5: what the backend calls (pairing, settings, upload)
   --------------------------------------------------------------------- */
SET NOCOUNT ON;
DECLARE @u5 INT = (SELECT TOP 1 user_id FROM core.users WHERE phone = '01000000001');

-- 5a) register a new vest twice: one row only
EXEC core.usp_register_device @serial_number = 'VP-TEST-0002', @fw_version = '0.3.0';
EXEC core.usp_register_device @serial_number = 'VP-TEST-0002';
IF (SELECT COUNT(*) FROM core.devices WHERE serial_number = 'VP-TEST-0002') = 1
    PRINT N'OK: registering twice keeps one device';
ELSE PRINT N'FAIL: registering twice made two devices';

-- 5b) pairing code 'TEST-CODE1': only SHA-256(salt + code) is stored
DECLARE @salt VARBINARY(16) = CAST(NEWID() AS VARBINARY(16));
DECLARE @good VARBINARY(32) = HASHBYTES('SHA2_256', @salt + CAST('TEST-CODE1' AS VARBINARY(100)));
DECLARE @bad  VARBINARY(32) = HASHBYTES('SHA2_256', @salt + CAST('WRONG-CODE' AS VARBINARY(100)));
EXEC core.usp_save_pairing_code @serial_number = 'VP-TEST-0002', @code_hash = @good, @salt = @salt;
DECLARE @pair TABLE (n INT IDENTITY(1,1), result VARCHAR(20), device_id INT, attempts_left INT);
INSERT INTO @pair (result, device_id, attempts_left) EXEC core.usp_pair_device @serial_number = 'VP-TEST-0002', @code_hash = @bad, @user_id = @u5;
INSERT INTO @pair (result, device_id, attempts_left) EXEC core.usp_pair_device @serial_number = 'VP-TEST-0002', @code_hash = @good, @user_id = @u5;
INSERT INTO @pair (result, device_id, attempts_left) EXEC core.usp_pair_device @serial_number = 'VP-TEST-0002', @code_hash = @good, @user_id = @u5;
SELECT result, device_id, attempts_left FROM @pair ORDER BY n;   -- expected: wrong_code (4 left), paired, no_code (the code is cleared after pairing)
IF (SELECT STRING_AGG(result, ',') WITHIN GROUP (ORDER BY n) FROM @pair) = 'wrong_code,paired,no_code'
   AND EXISTS (SELECT 1 FROM core.devices WHERE serial_number = 'VP-TEST-0002' AND user_id = @u5 AND pairing_code_hash IS NULL)
    PRINT N'OK: pairing (wrong code counted, right code pairs, code cleared)';
ELSE PRINT N'FAIL: pairing';

-- 5c) 5 wrong codes lock pairing
EXEC core.usp_save_pairing_code @serial_number = 'VP-TEST-0002', @code_hash = @good, @salt = @salt;
DELETE FROM @pair;
DECLARE @i INT = 0;
WHILE @i < 6
BEGIN
    INSERT INTO @pair (result, device_id, attempts_left) EXEC core.usp_pair_device @serial_number = 'VP-TEST-0002', @code_hash = @bad, @user_id = @u5;
    SET @i += 1;
END
INSERT INTO @pair (result, device_id, attempts_left) EXEC core.usp_pair_device @serial_number = 'VP-TEST-0002', @code_hash = @good, @user_id = @u5;
IF (SELECT COUNT(*) FROM @pair WHERE result = 'locked') = 3   -- the 5th wrong try, the 6th, and the right code after it
    PRINT N'OK: locked after 5 wrong codes, even for the right code';
ELSE PRINT N'FAIL: the pairing lock';

-- 5d) settings_version goes up by itself, and the Pi acknowledges it
DECLARE @v1 INT = (SELECT settings_version FROM core.v_user_settings WHERE user_id = @u5);
UPDATE core.user_settings SET warning_distance_m = 1.5 WHERE user_id = @u5;
DECLARE @v2 INT = (SELECT settings_version FROM core.v_user_settings WHERE user_id = @u5);
UPDATE core.users SET speech_rate = 'fast' WHERE user_id = @u5;
DECLARE @v3 INT = (SELECT settings_version FROM core.v_user_settings WHERE user_id = @u5);
IF @v2 = @v1 + 1 AND @v3 = @v2 + 1 PRINT N'OK: settings_version goes up on every change';
ELSE PRINT N'FAIL: settings_version did not go up';
EXEC core.usp_get_device_settings @serial_number = 'VP-TEST-0001';   -- one row, settings_version at the end
EXEC core.usp_ack_device_settings @serial_number = 'VP-TEST-0001', @settings_version = @v3;
IF EXISTS (SELECT 1 FROM core.devices WHERE serial_number = 'VP-TEST-0001' AND settings_acked_version = @v3)
    PRINT N'OK: the Pi acknowledged the settings';
ELSE PRINT N'FAIL: settings acknowledgement';

-- 5e) upload a batch from the Pi: 1 walk, 2 obstacles, 1 alert, 1 location row, 1 status row
DECLARE @walk UNIQUEIDENTIFIER = NEWID(), @ob1 UNIQUEIDENTIFIER = NEWID(), @ob2 UNIQUEIDENTIFIER = NEWID();
DECLARE @bid UNIQUEIDENTIFIER = NEWID();
DECLARE @t0 NVARCHAR(30) = CONVERT(NVARCHAR(30), DATEADD(DAY, -1, SYSUTCDATETIME()), 127) + N'Z';
DECLARE @batch NVARCHAR(MAX) = N'{
  "batch_id": "' + CAST(@bid AS NVARCHAR(36)) + N'",
  "tables": {
    "sessions":      [{"uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "started_at": "' + @t0 + N'", "kind": "live", "contract_version": "1.1.0"}],
    "obstacles":     [{"uuid": "' + CAST(@ob1 AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "track_id": 1, "class": "pole", "confidence": 0.9, "direction": "ahead", "ttc_s": 0.8},
                      {"uuid": "' + CAST(@ob2 AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "track_id": 2, "class": "curb", "direction": "left"}],
    "alerts":        [{"uuid": "' + CAST(NEWID() AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "obstacle_uuid": "' + CAST(@ob1 AS NVARCHAR(36)) + N'", "ts": "' + @t0 + N'", "alert_type": "obstacle", "priority": 1}],
    "location_logs": [{"uuid": "' + CAST(NEWID() AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "ts": "' + @t0 + N'", "method": "gps", "valid": 1, "lat": 30.0444, "lon": 31.2357, "accuracy_m": 4}],
    "device_status": [{"uuid": "' + CAST(NEWID() AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "ts": "' + @t0 + N'", "reason": "start", "internet": 1, "battery_pct": 90}]
  },
  "counts": {"sessions": 1, "obstacles": 2, "alerts": 1, "location_logs": 1, "device_status": 1}
}';
-- the backend reads two results: rows per table (new / duplicate), then the days to rebuild
EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0001', @batch = @batch;   -- expected: all new
IF EXISTS (SELECT 1 FROM sync.batches WHERE batch_id = @bid AND rows_sent = 6 AND rows_new = 6 AND rows_duplicate = 0)
    PRINT N'OK: upload saved 6 new rows';
ELSE PRINT N'FAIL: upload (first time)';

-- the same batch again (the answer was lost): nothing doubles
EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0001', @batch = @batch;   -- expected: all duplicate
IF EXISTS (SELECT 1 FROM sync.batches WHERE batch_id = @bid AND times_received = 2 AND rows_new = 0 AND rows_duplicate = 6)
   AND (SELECT COUNT(*) FROM ai.obstacles AS o JOIN ai.sessions AS s ON s.session_id = o.session_id WHERE s.uuid = @walk) = 2
    PRINT N'OK: the same batch twice gives 6 duplicates and no copies';
ELSE PRINT N'FAIL: upload sent twice';

-- the walk ended on the Pi after the first upload: its row comes again and is updated
DECLARE @t1 NVARCHAR(30) = CONVERT(NVARCHAR(30), DATEADD(MINUTE, 30, DATEADD(DAY, -1, SYSUTCDATETIME())), 127) + N'Z';
DECLARE @batch3 NVARCHAR(MAX) = N'{"batch_id": "' + CAST(NEWID() AS NVARCHAR(36)) + N'",
  "tables": {"sessions": [{"uuid": "' + CAST(@walk AS NVARCHAR(36)) + N'", "started_at": "' + @t0 + N'", "ended_at": "' + @t1 + N'", "end_battery_pct": 80, "kind": "live"}]},
  "counts": {"sessions": 1}}';
EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0001', @batch = @batch3;
IF EXISTS (SELECT 1 FROM ai.sessions WHERE uuid = @walk AND end_battery_pct = 80 AND ended_at IS NOT NULL)
    PRINT N'OK: a changed row is updated, not copied';
ELSE PRINT N'FAIL: updating an uploaded walk';

-- wrong counts: refused, nothing saved
DECLARE @bad_batch NVARCHAR(MAX) = REPLACE(@batch, N'"obstacles": 2', N'"obstacles": 3');
DECLARE @rows_before INT = (SELECT COUNT(*) FROM ai.obstacles);
BEGIN TRY
    EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0001', @batch = @bad_batch;
    PRINT N'FAIL: a batch with wrong counts was accepted';
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 50400 AND (SELECT COUNT(*) FROM ai.obstacles) = @rows_before
        PRINT N'OK: wrong counts refused (error 50400 -> HTTP 400), nothing saved';
    ELSE PRINT N'FAIL: wrong counts gave ' + ERROR_MESSAGE();
END CATCH;

-- a row whose walk was never uploaded: refused
DECLARE @orphan NVARCHAR(MAX) = N'{"batch_id": "' + CAST(NEWID() AS NVARCHAR(36)) + N'",
  "tables": {"obstacles": [{"uuid": "' + CAST(NEWID() AS NVARCHAR(36)) + N'", "session_uuid": "' + CAST(NEWID() AS NVARCHAR(36)) + N'", "track_id": 9}]},
  "counts": {"obstacles": 1}}';
BEGIN TRY
    EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0001', @batch = @orphan;
    PRINT N'FAIL: a row of an unknown walk was accepted';
END TRY
BEGIN CATCH PRINT N'OK: rows of a walk that was not uploaded are refused'; END CATCH;

-- another vest cannot write into this walk
BEGIN TRY
    EXEC sync.usp_ingest_batch @serial_number = 'VP-TEST-0002', @batch = @batch;
    PRINT N'FAIL: another device changed this device''s rows';
END TRY
BEGIN CATCH PRINT N'OK: a device can only upload into its own walks'; END CATCH;

-- an unknown vest: 50404
BEGIN TRY
    EXEC sync.usp_ingest_batch @serial_number = 'VP-NOBODY', @batch = @batch;
    PRINT N'FAIL: an unknown device was accepted';
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 50404 PRINT N'OK: unknown device refused (50404 -> HTTP 404)';
    ELSE PRINT N'FAIL: unknown device gave ' + ERROR_MESSAGE();
END CATCH;

SELECT TOP 5 * FROM sync.batches ORDER BY last_received DESC;
SELECT * FROM ai.v_device_last_status WHERE serial_number = 'VP-TEST-0001';   -- last_sync_at is set now
PRINT N'PART 5 done.';
GO

/* ---------------------------------------------------------------------
   PART 4 (optional): test deleting a user with ALL their data.
   Change 0 to 1 below, then run the file again.
   --------------------------------------------------------------------- */
DECLARE @run_delete_test BIT = 0;

IF @run_delete_test = 1
BEGIN
    DECLARE @u INT = (SELECT TOP 1 user_id FROM core.users WHERE phone = '01000000001');
    EXEC core.usp_delete_user_data @user_id = @u;

    -- every number below should be 0
    SELECT
        (SELECT COUNT(*) FROM core.users              WHERE user_id = @u) AS users_left,
        (SELECT COUNT(*) FROM core.emergency_contacts WHERE user_id = @u) AS contacts_left,
        (SELECT COUNT(*) FROM core.user_caregivers    WHERE user_id = @u) AS links_left,
        (SELECT COUNT(*) FROM ai.sessions             WHERE user_id = @u) AS sessions_left,
        (SELECT COUNT(*) FROM ai.emergency_events     WHERE user_id = @u) AS emergencies_left,
        (SELECT COUNT(*) FROM ai.wellbeing_checks     WHERE user_id = @u) AS wellbeing_left,
        (SELECT COUNT(*) FROM ai.daily_summary        WHERE user_id = @u) AS summaries_left,
        (SELECT COUNT(*) FROM ai.routes               WHERE user_id = @u) AS routes_left,
        (SELECT COUNT(*) FROM ai.place_memory WHERE chroma_id LIKE 'chroma-test-%')             AS places_left,
        (SELECT COUNT(*) FROM ai.blackbox_snapshots WHERE file_path LIKE N'/data/blackbox/test_%') AS blackbox_left,
        (SELECT COUNT(*) FROM core.devices WHERE serial_number IN ('VP-TEST-0001', 'VP-TEST-0002') AND user_id IS NOT NULL) AS device_still_linked,
        (SELECT COUNT(*) FROM core.user_settings      WHERE user_id = @u) AS settings_left,
        (SELECT COUNT(*) FROM ai.device_status AS s JOIN core.devices AS d ON d.device_id = s.device_id
            WHERE d.serial_number = 'VP-TEST-0001' AND s.reason IN ('start', 'every', 'end')) AS walk_status_left;

    PRINT N'PART 4 done: check that every number in the result is 0.';
END
GO

SET NOEXEC OFF;   -- back to normal (matters only if the master check above stopped the file)
GO
