"""VisionPath data flow contract.

Single source of truth for every message passed between pipeline stages:
camera -> detection -> fusion -> tracking/TTC -> risk scoring -> haptic/voice,
plus the side messages added in 1.1.0: location, motion, landmark matches,
voice intents and emergencies.

Standard library only (Python 3.10+), so it runs on the Pi, in CI and in the
replay harness with nothing to install.

Rules every producer follows (see contracts/README.md for the full spec):
  * t_mono_ns   = time.monotonic_ns() when the message is published (Pi clock).
  * t_origin_ns = t_mono_ns of the sensor reading this message derives from.
                  Copied unchanged down the pipeline, so
                  t_mono_ns - t_origin_ns is the latency up to that stage.
  * confidence  = 0.0..1.0 on every message.
  * bearing     = left / ahead / right on every message; null is allowed only
                  on message types where SPATIAL is False.
  * Units: metres, seconds, metres per second, degrees (negative = left).
"""
from __future__ import annotations

import json
import re
import threading
import time
import typing
from dataclasses import dataclass, field, fields, is_dataclass
from enum import Enum
from typing import ClassVar, Optional

SCHEMA_VERSION = "1.1.0"

# |bearing_deg| <= this is "ahead". Tunable, but changing it is a minor bump.
AHEAD_HALF_WIDTH_DEG = 15.0

# emergency_event rules shared with the backend API.
EVENT_ID_PATTERN = re.compile(r"[A-Za-z0-9-]{8,64}")
EVENT_EXTRA_MAX_BYTES = 16 * 1024      # the whole API payload is capped at 16 KB; no media
BUTTON_MIN_HOLD_MS = 2000              # shorter presses are not emergencies (the server rejects them)


class ContractError(ValueError):
    """Raised when a message breaks the contract."""


# --------------------------------------------------------------------------
# Enums (adding a member = minor bump; removing or renaming = major bump)
# --------------------------------------------------------------------------
class Bearing(str, Enum):
    LEFT = "left"
    AHEAD = "ahead"
    RIGHT = "right"


class HazardClass(str, Enum):
    CURB = "curb"
    STEP = "step"
    POLE = "pole"
    PEDESTRIAN = "pedestrian"
    OVERHEAD = "overhead"          # branches, signs, hanging objects at head height
    MANHOLE = "manhole"            # open manhole
    POTHOLE = "pothole"
    MOTORBIKE = "motorbike"
    TUKTUK = "tuktuk"
    HANGING_CABLE = "hanging_cable"
    VEHICLE = "vehicle"
    DROP = "drop"                  # negative obstacle from the ground plane
    UNKNOWN_OBSTACLE = "unknown_obstacle"  # class agnostic corridor check / ultrasonic only


class SensorSource(str, Enum):
    CAMERA = "camera"
    DEPTH = "depth"
    ULTRASONIC = "ultrasonic"


class CaptureSource(str, Enum):
    WEBCAM = "webcam"
    OAKD = "oakd"
    REPLAY = "replay"


class Priority(str, Enum):
    CRITICAL = "critical"
    HIGH = "high"
    MEDIUM = "medium"
    LOW = "low"
    INFO = "info"

    @property
    def rank(self) -> int:
        """Lower is more urgent. Use this for sorting, never the string."""
        return ["critical", "high", "medium", "low", "info"].index(self.value)


class ReasonCode(str, Enum):
    TTC_BELOW_THRESHOLD = "ttc_below_threshold"
    CLOSE_RANGE = "close_range"
    CORRIDOR_BLOCKED = "corridor_blocked"
    DROP_AHEAD = "drop_ahead"
    OVERHEAD_HAZARD = "overhead_hazard"
    LOW_CONFIDENCE = "low_confidence"     # e.g. rain or fog lowered system confidence
    SYSTEM_FAULT = "system_fault"


class Channel(str, Enum):
    HAPTIC = "haptic"
    VOICE = "voice"


class Language(str, Enum):
    AR = "ar"
    EN = "en"


class LocationMethod(str, Enum):
    """How localization got the position (Mariam)."""
    GPS = "gps"
    DEAD_RECKONING = "dead_reckoning"      # steps and heading since the last good fix
    LOOP_CLOSED = "loop_closed"            # corrected by a landmark_match


class EmergencyKind(str, Enum):
    """Names agreed with the backend (Abdelrahman). Same strings in the API and the database."""
    FALL = "fall"
    BUTTON = "button"
    WELLBEING = "wellbeing"
    BATTERY_CRITICAL = "battery_critical"
    SOS_VOICE = "sos_voice"
    GEOFENCE_EXIT = "geofence_exit"


class EmergencyState(str, Enum):
    # sent by the Pi
    TRIGGERED = "triggered"
    CANCELLED = "cancelled"
    RESOLVED = "resolved"
    # sent by san_agent when the server reports them
    DISPATCHED = "dispatched"
    DELIVERED = "delivered"
    FAILED = "failed"
    ACKNOWLEDGED = "acknowledged"


class CallChoice(str, Enum):
    AMBULANCE = "ambulance"
    POLICE = "police"
    FIRE = "fire"
    CAREGIVER = "caregiver"


class WellbeingOutcome(str, Enum):
    OKAY_VOICE = "okay_voice"
    OKAY_BUTTON = "okay_button"
    ESCALATED = "escalated"                # no answer: the caregiver was told
    OVERRIDDEN_BY_FALL = "overridden_by_fall"


class NotificationStatus(str, Enum):
    NOT_NEEDED = "not_needed"
    QUEUED = "queued"
    SENT = "sent"
    ACKNOWLEDGED = "acknowledged"
    FAILED = "failed"


class VoiceIntentName(str, Enum):
    """What the voice module understood. The words that trigger each one belong to Mostafa."""
    START = "start"
    STOP = "stop"
    REPEAT = "repeat"
    WHY = "why"                            # speaks the last alert's reason
    IM_OKAY = "im_okay"
    SOS = "sos"
    CANCEL_EMERGENCY = "cancel_emergency"
    CALL_AMBULANCE = "call_ambulance"
    CALL_POLICE = "call_police"
    CALL_FIRE = "call_fire"
    CALL_CAREGIVER = "call_caregiver"


def bearing_from_deg(deg: float) -> Bearing:
    """Single shared rule for turning an angle into left / ahead / right."""
    if deg < -AHEAD_HALF_WIDTH_DEG:
        return Bearing.LEFT
    if deg > AHEAD_HALF_WIDTH_DEG:
        return Bearing.RIGHT
    return Bearing.AHEAD


def now_ns() -> int:
    """The one clock the whole pipeline uses."""
    return time.monotonic_ns()


# --------------------------------------------------------------------------
# Generic (de)serialisation helpers
# --------------------------------------------------------------------------
def _coerce(value, hint):
    origin = typing.get_origin(hint)
    args = typing.get_args(hint)
    if origin is typing.Union:                       # Optional[X]
        if value is None:
            return None
        inner = [a for a in args if a is not type(None)][0]
        return _coerce(value, inner)
    if origin is list:
        if not isinstance(value, list):
            raise ContractError(f"expected list, got {type(value).__name__}")
        return [_coerce(v, args[0]) for v in value]
    if isinstance(hint, type) and issubclass(hint, Enum):
        try:
            return hint(value)
        except ValueError:
            allowed = [m.value for m in hint]
            raise ContractError(f"{value!r} is not one of {allowed}") from None
    if isinstance(hint, type) and is_dataclass(hint):
        if isinstance(value, hint):
            return value
        if not isinstance(value, dict):
            raise ContractError(f"expected object for {hint.__name__}")
        return _build(hint, value)
    if hint is float and isinstance(value, int) and not isinstance(value, bool):
        return float(value)
    if hint in (int, float, str, bool):
        if not isinstance(value, hint) or (hint is int and isinstance(value, bool)):
            raise ContractError(f"expected {hint.__name__}, got {value!r}")
    return value


def _build(cls, data: dict):
    known = {f.name for f in fields(cls)}
    unknown = set(data) - known
    if unknown:
        raise ContractError(f"{cls.__name__}: unknown field(s) {sorted(unknown)}")
    try:
        return cls(**data)
    except TypeError as e:  # missing required field
        raise ContractError(f"{cls.__name__}: {e}") from None


def _to_plain(value):
    if isinstance(value, Enum):
        return value.value
    if is_dataclass(value):
        return {f.name: _to_plain(getattr(value, f.name)) for f in fields(value)}
    if isinstance(value, list):
        return [_to_plain(v) for v in value]
    return value


def _check_unit(name: str, value: Optional[float]) -> None:
    if value is not None and not 0.0 <= value <= 1.0:
        raise ContractError(f"{name} must be within 0.0..1.0, got {value}")


def _check_non_negative(name: str, value: Optional[float]) -> None:
    if value is not None and value < 0:
        raise ContractError(f"{name} must be >= 0, got {value}")


def _check_lat_lon(lat: Optional[float], lon: Optional[float]) -> None:
    if (lat is None) != (lon is None):
        raise ContractError("lat and lon go together: both or neither")
    if lat is not None and not -90.0 <= lat <= 90.0:
        raise ContractError(f"lat must be within -90..90, got {lat}")
    if lon is not None and not -180.0 <= lon <= 180.0:
        raise ContractError(f"lon must be within -180..180, got {lon}")


class _Validated:
    """Coerces every field to its declared type, then runs validate()."""

    def __post_init__(self):
        hints = typing.get_type_hints(type(self))
        for f in fields(self):
            setattr(self, f.name, _coerce(getattr(self, f.name), hints[f.name]))
        self.validate()

    def validate(self) -> None:  # overridden where needed
        pass


# --------------------------------------------------------------------------
# Nested value types
# --------------------------------------------------------------------------
@dataclass
class BBox(_Validated):
    """Normalised image coordinates, 0..1, origin top left."""
    x1: float
    y1: float
    x2: float
    y2: float

    def validate(self):
        for n in ("x1", "y1", "x2", "y2"):
            _check_unit(f"bbox.{n}", getattr(self, n))
        if self.x2 <= self.x1 or self.y2 <= self.y1:
            raise ContractError("bbox needs x2 > x1 and y2 > y1")


@dataclass
class DetectedObject(_Validated):
    hazard: HazardClass
    score: float                       # raw model score 0..1
    bbox: BBox
    bearing: Bearing
    bearing_deg: float
    depth_m: Optional[float] = None    # null until the OAK D depth stream is used

    def validate(self):
        _check_unit("score", self.score)
        _check_non_negative("depth_m", self.depth_m)


@dataclass
class Reason(_Validated):
    """Why an alert fired. Spoken by the 'why?' voice command."""
    code: ReasonCode
    ttc_s: Optional[float] = None
    distance_m: Optional[float] = None
    detail: str = ""

    def validate(self):
        _check_non_negative("reason.ttc_s", self.ttc_s)
        _check_non_negative("reason.distance_m", self.distance_m)


# --------------------------------------------------------------------------
# Messages
# --------------------------------------------------------------------------
_REGISTRY: dict[str, type] = {}


def _register(cls):
    _REGISTRY[cls.MSG_TYPE] = cls
    return cls


@dataclass(kw_only=True)
class Message(_Validated):
    """Envelope carried by every message."""
    MSG_TYPE: ClassVar[str] = ""
    SPATIAL: ClassVar[bool] = True     # if True, bearing must not be null

    seq: int                           # per source, starts at 0, +1 per message
    t_mono_ns: int
    t_origin_ns: int
    source: str                        # producing module, e.g. "detector"
    confidence: float
    bearing: Optional[Bearing]
    schema_version: str = SCHEMA_VERSION

    def __post_init__(self):
        super().__post_init__()
        _check_unit("confidence", self.confidence)
        if self.seq < 0:
            raise ContractError("seq must be >= 0")
        if self.t_origin_ns > self.t_mono_ns:
            raise ContractError("t_origin_ns cannot be later than t_mono_ns")
        if self.SPATIAL and self.bearing is None:
            raise ContractError(f"{self.MSG_TYPE}: bearing is required")
        if not self.source:
            raise ContractError("source must not be empty")

    # -- serialisation ------------------------------------------------------
    def to_dict(self) -> dict:
        d = {"msg_type": self.MSG_TYPE}
        d.update(_to_plain(self))
        return d

    def to_json(self) -> str:
        return json.dumps(self.to_dict(), separators=(",", ":"), sort_keys=True)

    def latency_ms(self) -> float:
        """Time from the original sensor reading to this message."""
        return (self.t_mono_ns - self.t_origin_ns) / 1e6


@_register
@dataclass(kw_only=True)
class CameraFrame(Message):
    MSG_TYPE: ClassVar[str] = "camera_frame"
    SPATIAL: ClassVar[bool] = False
    frame_id: int
    capture: CaptureSource
    camera_id: str
    width: int
    height: int
    image_ref: str                     # shared memory key or file path, never pixels


@_register
@dataclass(kw_only=True)
class UltrasonicReading(Message):
    MSG_TYPE: ClassVar[str] = "ultrasonic_reading"
    sensor_id: str
    mount_deg: float                   # where the sensor points, negative = left
    distance_m: Optional[float]        # null = no echo within range

    def validate(self):
        _check_non_negative("distance_m", self.distance_m)


@_register
@dataclass(kw_only=True)
class DetectionSet(Message):
    """One per processed frame, even when objects is empty."""
    MSG_TYPE: ClassVar[str] = "detection_set"
    SPATIAL: ClassVar[bool] = False
    frame_id: int
    model_id: str                      # e.g. "yolo11n-hazard-int8-v3"
    objects: list[DetectedObject] = field(default_factory=list)


@_register
@dataclass(kw_only=True)
class FusedObstacle(Message):
    MSG_TYPE: ClassVar[str] = "fused_obstacle"
    obstacle_id: int                   # unique within one fusion cycle
    frame_id: Optional[int]            # null in ultrasonic only (camera down) mode
    hazard: HazardClass
    distance_m: float
    bearing_deg: float
    sources: list[SensorSource]

    def validate(self):
        _check_non_negative("distance_m", self.distance_m)
        if not self.sources:
            raise ContractError("sources must list at least one sensor")


@_register
@dataclass(kw_only=True)
class Track(Message):
    MSG_TYPE: ClassVar[str] = "track"
    track_id: int                      # persistent across frames
    hazard: HazardClass
    distance_m: float
    bearing_deg: float
    closing_speed_mps: float           # positive = getting closer
    ttc_s: Optional[float]             # null when not approaching
    ego_compensated: bool              # True once the user's own motion is removed
    age_frames: int

    def validate(self):
        _check_non_negative("distance_m", self.distance_m)
        _check_non_negative("ttc_s", self.ttc_s)
        if self.closing_speed_mps <= 0 and self.ttc_s is not None:
            raise ContractError("ttc_s must be null when the object is not approaching")


@_register
@dataclass(kw_only=True)
class RiskAlert(Message):
    MSG_TYPE: ClassVar[str] = "risk_alert"
    alert_id: int
    hazard: HazardClass
    priority: Priority
    reason: Reason
    track_id: Optional[int] = None     # null for system faults or ultrasonic only alerts


@_register
@dataclass(kw_only=True)
class OutputCommand(Message):
    """What the haptic or voice module must play. Pattern and line IDs belong
    to the haptic and voice modules; the contract only carries the ID."""
    MSG_TYPE: ClassVar[str] = "output_command"
    SPATIAL: ClassVar[bool] = False    # faults and low battery have no direction
    command_id: int
    channel: Channel
    priority: Priority
    interrupt: bool                    # may cut off lower priority output
    alert_id: Optional[int] = None
    haptic_pattern: Optional[str] = None
    intensity: Optional[float] = None
    voice_line: Optional[str] = None
    language: Optional[Language] = None

    def validate(self):
        _check_unit("intensity", self.intensity)
        if self.channel is Channel.HAPTIC:
            if not self.haptic_pattern or self.intensity is None:
                raise ContractError("haptic commands need haptic_pattern and intensity")
        if self.channel is Channel.VOICE:
            if not self.voice_line or self.language is None:
                raise ContractError("voice commands need voice_line and language")


@_register
@dataclass(kw_only=True)
class LocationLog(Message):
    """Where the user is, once a second (Mariam's localization, source "localization").
    confidence = 1 - accuracy_m / 15, clamped to 0.05..1, and 0 when valid is False."""
    MSG_TYPE: ClassVar[str] = "location_log"
    SPATIAL: ClassVar[bool] = False
    method: LocationMethod
    valid: bool
    lat: Optional[float]               # null when there is no GPS based position
    lon: Optional[float]
    east_m: Optional[float]            # metres from the start / entrance anchor, east = +
    north_m: Optional[float]           # north = +
    accuracy_m: Optional[float]
    age_s: float                       # seconds since this position was measured
    steps: int                         # step count since the session started

    def validate(self):
        _check_lat_lon(self.lat, self.lon)
        if (self.east_m is None) != (self.north_m is None):
            raise ContractError("east_m and north_m go together: both or neither")
        _check_non_negative("accuracy_m", self.accuracy_m)
        _check_non_negative("age_s", self.age_s)
        if self.steps < 0:
            raise ContractError("steps must be >= 0")
        if self.valid:
            if self.accuracy_m is None:
                raise ContractError("a valid location needs accuracy_m")
            if self.lat is None and self.east_m is None:
                raise ContractError("a valid location needs lat/lon or east_m/north_m")
        elif self.confidence != 0.0:
            raise ContractError("confidence must be 0 when valid is false")


@_register
@dataclass(kw_only=True)
class MotionState(Message):
    """Moving or still. Sent once a second and at every change (Mariam)."""
    MSG_TYPE: ClassVar[str] = "motion_state"
    SPATIAL: ClassVar[bool] = False
    moving: bool
    still_since_ns: Optional[int]      # t_mono_ns when the user stopped; null while moving
    heartbeat: bool = False            # True = the once a second repeat, nothing changed

    def validate(self):
        if self.moving and self.still_since_ns is not None:
            raise ContractError("still_since_ns must be null while moving")
        if not self.moving and self.still_since_ns is None:
            raise ContractError("still_since_ns is required when not moving")
        if self.still_since_ns is not None and self.still_since_ns > self.t_mono_ns:
            raise ContractError("still_since_ns cannot be later than t_mono_ns")


@_register
@dataclass(kw_only=True)
class LandmarkMatch(Message):
    """This place was seen on an earlier walk (landmark memory -> localization loop closure).
    Localization ignores matches with similarity below 0.6."""
    MSG_TYPE: ClassVar[str] = "landmark_match"
    map_east_m: float                  # where the earlier walk stored the landmark, localization map
    map_north_m: float
    distance_m: float                  # where it is now, from the user
    bearing_deg: float                 # from the user's facing direction, negative = left
    similarity: float                  # how alike the two fingerprints are, 0..1
    track_id: Optional[int] = None     # the track that was recognised
    hazard: Optional[HazardClass] = None
    matched_session: Optional[int] = None  # the earlier walk it was stored on
    landmark_id: Optional[str] = None  # id of the matched fingerprint in the landmark store

    def validate(self):
        _check_non_negative("distance_m", self.distance_m)
        _check_unit("similarity", self.similarity)


@_register
@dataclass(kw_only=True)
class VoiceIntent(Message):
    """A command the voice module understood (Mostafa)."""
    MSG_TYPE: ClassVar[str] = "voice_intent"
    SPATIAL: ClassVar[bool] = False
    intent: VoiceIntentName
    language: Optional[Language] = None
    text: Optional[str] = None         # what was heard, for debugging only


@_register
@dataclass(kw_only=True)
class EmergencyEvent(Message):
    """One emergency and every change to it, all with the same event_id.
    Sent by the emergency module (Abdelrahman) after the outbox has it; the datalogger
    is the only writer to the database and upserts by event_id."""
    MSG_TYPE: ClassVar[str] = "emergency_event"
    SPATIAL: ClassVar[bool] = False
    event_id: str                      # 8..64 of A-Z a-z 0-9 -
    kind: Optional[EmergencyKind]      # required when state is triggered; may be null on updates
    state: Optional[EmergencyState]    # null only when the message just adds call_choice
    call_choice: Optional[CallChoice] = None
    lat: Optional[float] = None
    lon: Optional[float] = None
    accuracy_m: Optional[float] = None
    reason: Optional[str] = None       # e.g. user_ok_voice, user_ok_button, returned_to_safe_zone
    extra: Optional[dict] = None       # small JSON object, e.g. hold_ms, stationary_minutes, battery_percent

    def validate(self):
        if not EVENT_ID_PATTERN.fullmatch(self.event_id):
            raise ContractError("event_id must be 8..64 characters of letters, digits and '-'")
        if self.state is None and self.call_choice is None:
            raise ContractError("an emergency_event needs a state or a call_choice")
        if self.state is EmergencyState.TRIGGERED and self.kind is None:
            raise ContractError("a triggered emergency needs its kind")
        _check_lat_lon(self.lat, self.lon)
        _check_non_negative("accuracy_m", self.accuracy_m)
        if self.extra is not None:
            if not isinstance(self.extra, dict) or not all(isinstance(k, str) for k in self.extra):
                raise ContractError("extra must be a JSON object with string keys")
            try:
                size = len(json.dumps(self.extra, separators=(",", ":")).encode())
            except (TypeError, ValueError):
                raise ContractError("extra must be plain JSON (numbers, strings, lists, objects)") from None
            if size > EVENT_EXTRA_MAX_BYTES:
                raise ContractError(f"extra is {size} bytes, the limit is {EVENT_EXTRA_MAX_BYTES}")
        if self.kind is EmergencyKind.BUTTON and self.state is EmergencyState.TRIGGERED:
            hold = (self.extra or {}).get("hold_ms")
            if isinstance(hold, bool) or not isinstance(hold, (int, float)) or hold < BUTTON_MIN_HOLD_MS:
                raise ContractError(f"a button emergency needs extra.hold_ms >= {BUTTON_MIN_HOLD_MS}")


@_register
@dataclass(kw_only=True)
class WellbeingCheck(Message):
    """One "are you okay?" check, sent when it ends (wellbeing module -> datalogger).
    Times are t_mono_ns values of the Pi clock, like the envelope."""
    MSG_TYPE: ClassVar[str] = "wellbeing_check"
    SPATIAL: ClassVar[bool] = False
    check_uid: str                     # a uuid made by the wellbeing module, one per check
    started_ns: int                    # first question
    interval_min: float                # the interval in force
    attempts: int                      # questions asked, 1 or 2
    outcome: Optional[WellbeingOutcome]  # null only if the module stopped during the check
    notification_status: NotificationStatus
    stationary_since_ns: Optional[int] = None
    responded_ns: Optional[int] = None
    ended_ns: Optional[int] = None
    emergency_event_id: Optional[str] = None   # the emergency_event made when it escalated
    lat: Optional[float] = None
    lon: Optional[float] = None

    def validate(self):
        if not self.check_uid:
            raise ContractError("check_uid must not be empty")
        if not 1 <= self.attempts <= 2:
            raise ContractError("attempts must be 1 or 2")
        if self.interval_min <= 0:
            raise ContractError("interval_min must be > 0")
        if self.emergency_event_id is not None and not EVENT_ID_PATTERN.fullmatch(self.emergency_event_id):
            raise ContractError("emergency_event_id must be 8..64 characters of letters, digits and '-'")
        _check_lat_lon(self.lat, self.lon)
        for name in ("stationary_since_ns", "responded_ns", "ended_ns"):
            v = getattr(self, name)
            if v is not None and v > self.t_mono_ns:
                raise ContractError(f"{name} cannot be later than t_mono_ns")


# --------------------------------------------------------------------------
# Envelope helper
# --------------------------------------------------------------------------
class Stamper:
    """Fills the envelope for one producing module and counts its seq. Thread safe.

        stamp = Stamper("geofence")                  # one per source, per process
        msg = stamp.make(EmergencyEvent, confidence=0.9, event_id=..., kind="geofence_exit",
                         state="triggered", lat=30.04, lon=31.24)
        pub.send(msg.to_json())

    seq starts at 0 and only advances when a message is built, so a message that breaks the
    contract (ContractError) leaves no gap. t_origin_ns defaults to now.
    """

    def __init__(self, source: str, start_seq: int = 0):
        if not source:
            raise ContractError("source must not be empty")
        if start_seq < 0:
            raise ContractError("seq must be >= 0")
        self.source = source
        self._next = start_seq
        self._lock = threading.Lock()

    @property
    def next_seq(self) -> int:
        return self._next

    def make(self, cls: type, *, confidence: float, bearing=None,
             t_origin_ns: Optional[int] = None, **body) -> Message:
        if not (isinstance(cls, type) and issubclass(cls, Message) and cls.MSG_TYPE):
            raise ContractError("make() needs a message class, e.g. EmergencyEvent")
        with self._lock:
            t = now_ns()
            msg = cls(seq=self._next, t_mono_ns=t, t_origin_ns=t if t_origin_ns is None else t_origin_ns,
                      source=self.source, confidence=confidence, bearing=bearing, **body)
            self._next += 1
        return msg


# --------------------------------------------------------------------------
# Parsing entry points
# --------------------------------------------------------------------------
def _semver(v: str) -> tuple[int, int, int]:
    try:
        major, minor, patch = (int(p) for p in v.split("."))
    except (ValueError, AttributeError):
        raise ContractError(f"bad schema_version {v!r}") from None
    return major, minor, patch


def check_version(v: str) -> None:
    ours, theirs = _semver(SCHEMA_VERSION), _semver(v)
    if theirs[0] != ours[0]:
        raise ContractError(f"major version {theirs[0]} is incompatible with {ours[0]}")
    if theirs[1] > ours[1]:
        raise ContractError(
            f"message uses contract {v}, this code knows {SCHEMA_VERSION}: pull the latest contracts/"
        )
    # Older minor or any patch is fine: new fields are always optional.


def from_dict(data: dict) -> Message:
    if not isinstance(data, dict):
        raise ContractError("message must be a JSON object")
    data = dict(data)
    msg_type = data.pop("msg_type", None)
    cls = _REGISTRY.get(msg_type)
    if cls is None:
        raise ContractError(f"unknown msg_type {msg_type!r}")
    check_version(data.get("schema_version", ""))
    return _build(cls, data)


def from_json(text: str) -> Message:
    try:
        return from_dict(json.loads(text))
    except json.JSONDecodeError as e:
        raise ContractError(f"invalid JSON: {e}") from None


def message_types() -> dict[str, type]:
    return dict(_REGISTRY)
