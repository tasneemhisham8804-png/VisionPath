"""Contract tests. Run with: python -m unittest discover -s tests -v"""
import json
import pathlib
import unittest

from contracts import schema as c

SAMPLES = pathlib.Path(__file__).resolve().parent.parent / "contracts" / "samples"


def load(name):
    return json.loads((SAMPLES / name).read_text())


class GoldenSamples(unittest.TestCase):
    def test_every_sample_parses_and_round_trips(self):
        files = sorted(SAMPLES.glob("*.json"))
        self.assertTrue(files)
        for f in files:
            with self.subTest(sample=f.name):
                data = json.loads(f.read_text())
                self.assertEqual(c.from_dict(data).to_dict(), data)

    def test_every_message_type_has_a_sample(self):
        covered = {json.loads(f.read_text())["msg_type"] for f in SAMPLES.glob("*.json")}
        self.assertEqual(covered, set(c.message_types()))

    def test_chain_keeps_origin_and_latency_grows(self):
        lines = (SAMPLES / "chain_frame42.jsonl").read_text().splitlines()
        msgs = [c.from_json(line) for line in lines]
        frame = msgs[0]
        derived = [m for m in msgs if m.source not in ("camera", "ultrasonic")]
        for m in derived:
            self.assertEqual(m.t_origin_ns, frame.t_mono_ns)
        latencies = [m.latency_ms() for m in derived]
        self.assertEqual(latencies, sorted(latencies))


class EnvelopeRules(unittest.TestCase):
    def setUp(self):
        self.track = load("track.json")

    def bad(self, data):
        with self.assertRaises(c.ContractError):
            c.from_dict(data)

    def test_spatial_message_needs_bearing(self):
        self.track["bearing"] = None
        self.bad(self.track)

    def test_non_spatial_message_may_omit_bearing(self):
        c.from_dict(load("camera_frame.json"))

    def test_unknown_field_rejected(self):
        self.track["ttc"] = 1.0  # typo of ttc_s
        self.bad(self.track)

    def test_missing_field_rejected(self):
        del self.track["confidence"]
        self.bad(self.track)

    def test_confidence_range(self):
        self.track["confidence"] = 1.2
        self.bad(self.track)

    def test_origin_after_publish_rejected(self):
        self.track["t_origin_ns"] = self.track["t_mono_ns"] + 1
        self.bad(self.track)

    def test_bad_enum_rejected(self):
        self.track["bearing"] = "behind"
        self.bad(self.track)

    def test_wrong_types_rejected(self):
        self.track["track_id"] = "7"
        self.bad(self.track)

    def test_unknown_msg_type_rejected(self):
        self.track["msg_type"] = "trak"
        self.bad(self.track)


class Versioning(unittest.TestCase):
    def with_version(self, v):
        d = load("track.json")
        d["schema_version"] = v
        return d

    def test_other_major_rejected(self):
        major = int(c.SCHEMA_VERSION.split(".")[0])
        with self.assertRaises(c.ContractError):
            c.from_dict(self.with_version(f"{major + 1}.0.0"))

    def test_newer_minor_rejected(self):
        major, minor, _ = c.SCHEMA_VERSION.split(".")
        with self.assertRaises(c.ContractError):
            c.from_dict(self.with_version(f"{major}.{int(minor) + 1}.0"))

    def test_patch_difference_accepted(self):
        major, minor, _ = c.SCHEMA_VERSION.split(".")
        c.from_dict(self.with_version(f"{major}.{minor}.99"))


class StageRules(unittest.TestCase):
    def test_ttc_null_when_not_approaching(self):
        d = load("track.json")
        d["closing_speed_mps"] = -0.5
        with self.assertRaises(c.ContractError):
            c.from_dict(d)
        d["ttc_s"] = None
        c.from_dict(d)

    def test_haptic_command_needs_pattern(self):
        d = load("output_command_haptic.json")
        d["haptic_pattern"] = None
        with self.assertRaises(c.ContractError):
            c.from_dict(d)

    def test_voice_command_needs_language(self):
        d = load("output_command_voice.json")
        d["language"] = None
        with self.assertRaises(c.ContractError):
            c.from_dict(d)

    def test_bbox_must_be_normalised(self):
        d = load("detection_set.json")
        d["objects"][0]["bbox"]["x2"] = 640
        with self.assertRaises(c.ContractError):
            c.from_dict(d)

    def test_fusion_needs_a_source(self):
        d = load("fused_obstacle.json")
        d["sources"] = []
        with self.assertRaises(c.ContractError):
            c.from_dict(d)

    def test_bearing_rule(self):
        w = c.AHEAD_HALF_WIDTH_DEG
        self.assertEqual(c.bearing_from_deg(-w - 0.1), c.Bearing.LEFT)
        self.assertEqual(c.bearing_from_deg(-w), c.Bearing.AHEAD)
        self.assertEqual(c.bearing_from_deg(0), c.Bearing.AHEAD)
        self.assertEqual(c.bearing_from_deg(w), c.Bearing.AHEAD)
        self.assertEqual(c.bearing_from_deg(w + 0.1), c.Bearing.RIGHT)

    def test_priority_rank_order(self):
        ranked = sorted(c.Priority, key=lambda p: p.rank)
        self.assertEqual(ranked[0], c.Priority.CRITICAL)
        self.assertEqual(ranked[-1], c.Priority.INFO)


class LocationAndMotion(unittest.TestCase):
    def bad(self, data):
        with self.assertRaises(c.ContractError):
            c.from_dict(data)

    def test_valid_location_needs_accuracy(self):
        d = load("location_log.json")
        d["accuracy_m"] = None
        self.bad(d)

    def test_valid_location_needs_a_position(self):
        d = load("location_log.json")
        d.update(lat=None, lon=None, east_m=None, north_m=None)
        self.bad(d)

    def test_invalid_location_has_zero_confidence(self):
        d = load("location_log_no_fix.json")
        d["confidence"] = 0.3
        self.bad(d)

    def test_lat_and_lon_go_together(self):
        d = load("location_log.json")
        d["lon"] = None
        self.bad(d)

    def test_lat_range(self):
        d = load("location_log.json")
        d["lat"] = 91.0
        self.bad(d)

    def test_east_and_north_go_together(self):
        d = load("location_log.json")
        d["north_m"] = None
        self.bad(d)

    def test_unknown_method_rejected(self):
        d = load("location_log.json")
        d["method"] = "wifi"
        self.bad(d)

    def test_still_needs_still_since(self):
        d = load("motion_state.json")
        d["still_since_ns"] = None
        self.bad(d)

    def test_moving_has_no_still_since(self):
        d = load("motion_state.json")
        d["moving"] = True
        self.bad(d)
        d["still_since_ns"] = None
        c.from_dict(d)

    def test_still_since_not_in_the_future(self):
        d = load("motion_state.json")
        d["still_since_ns"] = d["t_mono_ns"] + 1
        self.bad(d)


class LandmarkAndVoice(unittest.TestCase):
    def bad(self, data):
        with self.assertRaises(c.ContractError):
            c.from_dict(data)

    def test_landmark_needs_bearing(self):
        d = load("landmark_match.json")
        d["bearing"] = None
        self.bad(d)

    def test_old_landmark_field_names_rejected(self):
        d = load("landmark_match.json")
        d["landmark_x_m"] = d.pop("map_east_m")
        self.bad(d)

    def test_similarity_range(self):
        d = load("landmark_match.json")
        d["similarity"] = 1.4
        self.bad(d)

    def test_landmark_optional_fields(self):
        d = load("landmark_match.json")
        for k in ("track_id", "hazard", "matched_session"):
            del d[k]
        c.from_dict(d)

    def test_agreed_intents(self):
        self.assertEqual({i.value for i in c.VoiceIntentName},
                         {"start", "stop", "repeat", "why", "im_okay", "sos", "cancel_emergency",
                          "call_ambulance", "call_police", "call_fire", "call_caregiver"})

    def test_unknown_intent_rejected(self):
        d = load("voice_intent.json")
        d["intent"] = "help_me"
        self.bad(d)


class Emergencies(unittest.TestCase):
    def bad(self, data):
        with self.assertRaises(c.ContractError):
            c.from_dict(data)

    def test_agreed_names(self):
        self.assertEqual({k.value for k in c.EmergencyKind},
                         {"fall", "button", "wellbeing", "battery_critical", "sos_voice", "geofence_exit"})
        self.assertEqual({s.value for s in c.EmergencyState},
                         {"triggered", "cancelled", "resolved", "dispatched", "delivered", "failed",
                          "acknowledged"})
        self.assertEqual({x.value for x in c.CallChoice}, {"ambulance", "police", "fire", "caregiver"})

    def test_event_id_rules(self):
        for bad_id in ("short", "has space-1234", "under_score1", "x" * 65, ""):
            d = load("emergency_event_fall.json")
            d["event_id"] = bad_id
            with self.subTest(event_id=bad_id):
                self.bad(d)

    def test_triggered_needs_kind(self):
        d = load("emergency_event_fall.json")
        d["kind"] = None
        self.bad(d)

    def test_update_without_kind_is_fine(self):
        c.from_dict(load("emergency_event_cancelled.json"))

    def test_call_choice_alone(self):
        d = load("emergency_event_cancelled.json")
        d.update(state=None, reason=None, call_choice="police")
        c.from_dict(d)
        d["call_choice"] = None
        self.bad(d)

    def test_button_needs_a_long_hold(self):
        d = load("emergency_event_triggered.json")
        d["extra"]["hold_ms"] = 1500
        self.bad(d)
        d["extra"]["hold_ms"] = True
        self.bad(d)
        del d["extra"]["hold_ms"]
        self.bad(d)
        d["extra"] = None
        self.bad(d)

    def test_extra_must_be_a_small_json_object(self):
        d = load("emergency_event_fall.json")
        d["extra"] = ["not", "an", "object"]
        self.bad(d)
        d["extra"] = {"photo": "x" * (c.EVENT_EXTRA_MAX_BYTES + 1)}
        self.bad(d)
        msg = c.from_dict(load("emergency_event_fall.json"))
        msg.extra = {"bad": {1, 2}}
        with self.assertRaises(c.ContractError):
            msg.validate()

    def test_location_rules(self):
        d = load("emergency_event_fall.json")
        d["lon"] = None
        self.bad(d)
        d = load("emergency_event_fall.json")
        d["accuracy_m"] = -1.0
        self.bad(d)


class WellbeingChecks(unittest.TestCase):
    def bad(self, data):
        with self.assertRaises(c.ContractError):
            c.from_dict(data)

    def test_attempts_are_one_or_two(self):
        d = load("wellbeing_check.json")
        d["attempts"] = 3
        self.bad(d)

    def test_outcome_names(self):
        d = load("wellbeing_check.json")
        d["outcome"] = "fine"
        self.bad(d)
        d["outcome"] = None                 # the module stopped during the check
        c.from_dict(d)

    def test_event_id_rule(self):
        d = load("wellbeing_check.json")
        d["emergency_event_id"] = "no"
        self.bad(d)

    def test_times_not_in_the_future(self):
        d = load("wellbeing_check.json")
        d["ended_ns"] = d["t_mono_ns"] + 1
        self.bad(d)


class StamperHelper(unittest.TestCase):
    def test_counts_seq_and_fills_envelope(self):
        stamp = c.Stamper("emergency")
        a = stamp.make(c.EmergencyEvent, confidence=1.0, event_id="evt-00000001", kind="sos_voice",
                       state="triggered")
        b = stamp.make(c.EmergencyEvent, confidence=1.0, event_id="evt-00000001", kind=None,
                       state="cancelled", reason="user_ok_voice")
        self.assertEqual((a.seq, b.seq), (0, 1))
        self.assertEqual(a.source, "emergency")
        self.assertEqual(a.t_origin_ns, a.t_mono_ns)
        self.assertLessEqual(a.t_mono_ns, b.t_mono_ns)
        self.assertEqual(c.from_json(b.to_json()).to_dict(), b.to_dict())

    def test_broken_message_leaves_no_gap(self):
        stamp = c.Stamper("geofence")
        with self.assertRaises(c.ContractError):
            stamp.make(c.EmergencyEvent, confidence=0.9, event_id="bad id", kind="geofence_exit",
                       state="triggered")
        ok = stamp.make(c.EmergencyEvent, confidence=0.9, event_id="geo-00000001", kind="geofence_exit",
                        state="triggered", lat=30.0, lon=31.0)
        self.assertEqual(ok.seq, 0)

    def test_origin_is_kept_and_checked(self):
        stamp = c.Stamper("wellbeing")
        origin = c.now_ns()
        msg = stamp.make(c.EmergencyEvent, confidence=1.0, t_origin_ns=origin, event_id="wb-000000001",
                         kind="wellbeing", state="triggered", extra={"stationary_minutes": 45})
        self.assertEqual(msg.t_origin_ns, origin)
        with self.assertRaises(c.ContractError):
            stamp.make(c.EmergencyEvent, confidence=1.0, t_origin_ns=c.now_ns() + 10**12,
                       event_id="wb-000000002", kind="wellbeing", state="triggered")
        self.assertEqual(stamp.next_seq, 1)

    def test_threads_get_unique_seq(self):
        import threading
        stamp = c.Stamper("emergency")
        seqs, lock = [], threading.Lock()

        def worker():
            for _ in range(200):
                m = stamp.make(c.VoiceIntent, confidence=1.0, intent="sos")
                with lock:
                    seqs.append(m.seq)

        threads = [threading.Thread(target=worker) for _ in range(4)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(sorted(seqs), list(range(800)))

    def test_rejects_bad_setup(self):
        with self.assertRaises(c.ContractError):
            c.Stamper("")
        with self.assertRaises(c.ContractError):
            c.Stamper("x").make(c.Message, confidence=1.0)


if __name__ == "__main__":
    unittest.main()
