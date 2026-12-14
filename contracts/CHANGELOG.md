# Contract changelog

Versioning: patch = wording only; minor = new optional field, new enum member or new message type; major = anything removed, renamed or changed in meaning. Every change needs a sample update and sign-off from the leads whose stages produce or consume the message.

## 1.1.0 (pending sign-off)
- New messages: location_log, motion_state, landmark_match, voice_intent, emergency_event, wellbeing_check.
- New enums: LocationMethod, EmergencyKind, EmergencyState, CallChoice, VoiceIntentName, WellbeingOutcome, NotificationStatus.
- New helper: Stamper (fills the envelope and counts seq per source, thread safe).
- landmark_match moves from landmarks/messages.py into the contract; landmark_x_m / landmark_y_m are renamed map_east_m / map_north_m, track_id / hazard become optional, and landmark_id (the matched fingerprint) is added.
- Older 1.0.0 messages and recordings still parse unchanged.

## 1.0.0 (Week 1, pending sign-off)
- Envelope: seq, t_mono_ns, t_origin_ns, source, confidence, bearing, schema_version.
- Messages: camera_frame, ultrasonic_reading, detection_set, fused_obstacle, track, risk_alert, output_command.

## Planned
- ego_motion (Mariam): waiting for her fields. Goes into 1.1.0 if they arrive before this is merged, otherwise 1.2.0.
- heartbeat (Abdelrahman): not part of 1.1.0; to be confirmed with Abdelrahman whether a bus message is still needed.
