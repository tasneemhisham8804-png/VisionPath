"""
Boot health check: are the camera, the AI HAT+, the IMU, the GPS and the ESP32 there?

    python -m bootcheck                 # check, print, save data/boot_check.json
    python -m bootcheck --record        # also save every failure as a fault in the on-device database
    python -m bootcheck --demo          # on the laptop: made-up devices that all answer

Runs when the Pi starts, before the modules (Tasneem adds it to the boot). Each device gets
one of: ok, FAIL, not set (its port is not in config/visionpath.toml yet), or missing library.

    camera   OAK-D-Lite found on USB (depthai)
    AI HAT+  the Hailo device file exists (/dev/hailo0)
    IMU      MPU-6050 answers on I2C: WHO_AM_I register 0x75 reads 0x68 (smbus2)
    GPS      NEO-6M sends NMEA lines on its serial port; says whether it has a fix (pyserial)
    ESP32    a heartbeat line arrives on its serial port within 3 heartbeats (pyserial)

No fix yet is not a failure: indoors the GPS often has none. Every setting is in the
[boot_check] section; the ports and the heartbeat time are filled when the devices are
connected (Tasneem) and the heartbeat is decided (Malak Emad).
"""

from __future__ import annotations

import time
from dataclasses import asdict, dataclass
from pathlib import Path

OK, FAIL, NOT_SET, MISSING = "ok", "FAIL", "not set", "missing library"
WHO_AM_I = 0x75
MPU6050_ID = 0x68

DEFAULTS = {
    "camera": "depthai",            # "depthai" = look for an OAK camera; "" = skip
    "hailo_device": "/dev/hailo0",
    "imu_i2c_bus": 1,
    "imu_address": 0x68,
    "gps_port": "",                 # e.g. "/dev/serial0"
    "gps_baud": 9600,
    "esp32_port": "",               # e.g. "/dev/ttyUSB0"
    "esp32_baud": 115200,
    "esp32_heartbeat_s": 0,         # 0 = not decided yet
    "esp32_heartbeat_text": "",     # blank = any line counts as a heartbeat
    "timeout_s": 5,
}


@dataclass
class Result:
    device: str
    status: str
    detail: str


def settings(cfg: dict | None) -> dict:
    s = dict(DEFAULTS)
    s.update((cfg or {}).get("boot_check") or {})
    return s


# ---------- one check per device; each takes the library as an argument so tests can pass a fake ----------

def check_camera(s: dict, dai=None) -> Result:
    if not s["camera"]:
        return Result("camera", NOT_SET, "camera check switched off in the config")
    if dai is None:
        try:
            import depthai as dai                         # pip install depthai
        except ImportError:
            return Result("camera", MISSING, "depthai is not installed (pip install depthai)")
    try:
        found = dai.Device.getAllAvailableDevices()
    except Exception as e:                                 # the USB stack can raise anything
        return Result("camera", FAIL, f"could not look for the camera: {e}")
    if not found:
        return Result("camera", FAIL, "no OAK camera found on USB")
    return Result("camera", OK, f"{len(found)} OAK camera found")


def check_hailo(s: dict, exists=None) -> Result:
    path = s["hailo_device"]
    if not path:
        return Result("AI HAT+", NOT_SET, "hailo_device is blank in the config")
    exists = exists or (lambda p: Path(p).exists())
    if exists(path):
        return Result("AI HAT+", OK, f"{path} is there")
    return Result("AI HAT+", FAIL, f"{path} not found: the AI HAT+ or its driver is missing")


def check_imu(s: dict, smbus=None) -> Result:
    if smbus is None:
        try:
            import smbus2 as smbus                        # pip install smbus2
        except ImportError:
            return Result("IMU", MISSING, "smbus2 is not installed (pip install smbus2)")
    bus, addr = int(s["imu_i2c_bus"]), int(s["imu_address"])
    try:
        with smbus.SMBus(bus) as b:
            who = b.read_byte_data(addr, WHO_AM_I)
    except (OSError, FileNotFoundError) as e:
        return Result("IMU", FAIL, f"no answer at 0x{addr:02x} on I2C bus {bus}: {e}")
    if who != MPU6050_ID:
        return Result("IMU", FAIL, f"WHO_AM_I is 0x{who:02x}, an MPU-6050 says 0x68")
    return Result("IMU", OK, f"MPU-6050 answers at 0x{addr:02x} on I2C bus {bus}")


def read_lines(port: str, baud: int, seconds: float, serial=None, clock=time.monotonic) -> list[str]:
    """The text lines a serial port sends within `seconds`."""
    if serial is None:
        import serial                                     # pip install pyserial
    lines, end = [], clock() + seconds
    with serial.Serial(port, baud, timeout=0.5) as p:
        while clock() < end:
            raw = p.readline()
            if raw:
                lines.append(raw.decode("ascii", errors="replace").strip())
    return lines


def gps_fix(lines: list[str]) -> bool | None:
    """From the NMEA GGA sentence: True = fix, False = no fix, None = no GGA seen."""
    seen = None
    for line in lines:
        f = line.split(",")
        if len(f) > 6 and f[0][-3:] == "GGA":
            seen = f[6] not in ("", "0")
            if seen:
                return True
    return seen


def check_gps(s: dict, serial=None, clock=time.monotonic) -> Result:
    if not s["gps_port"]:
        return Result("GPS", NOT_SET, "gps_port is blank in the config (fill it when the GPS is connected)")
    try:
        lines = read_lines(s["gps_port"], int(s["gps_baud"]), float(s["timeout_s"]), serial, clock)
    except ImportError:
        return Result("GPS", MISSING, "pyserial is not installed (pip install pyserial)")
    except OSError as e:
        return Result("GPS", FAIL, f"cannot open {s['gps_port']}: {e}")
    nmea = [l for l in lines if l.startswith("$")]
    if not nmea:
        return Result("GPS", FAIL, f"no NMEA lines on {s['gps_port']} in {s['timeout_s']} s")
    fix = gps_fix(nmea)
    state = "has a fix" if fix else "no fix yet (normal indoors)"
    return Result("GPS", OK, f"{len(nmea)} NMEA lines, {state}")


def check_esp32(s: dict, serial=None, clock=time.monotonic) -> Result:
    if not s["esp32_port"]:
        return Result("ESP32", NOT_SET, "esp32_port is blank in the config (fill it when the ESP32 is connected)")
    beat = float(s["esp32_heartbeat_s"])
    wait = max(3 * beat, float(s["timeout_s"])) if beat > 0 else float(s["timeout_s"])
    try:
        lines = read_lines(s["esp32_port"], int(s["esp32_baud"]), wait, serial, clock)
    except ImportError:
        return Result("ESP32", MISSING, "pyserial is not installed (pip install pyserial)")
    except OSError as e:
        return Result("ESP32", FAIL, f"cannot open {s['esp32_port']}: {e}")
    text = s["esp32_heartbeat_text"]
    beats = [l for l in lines if l and (not text or text in l)]
    if not beats:
        return Result("ESP32", FAIL, f"no heartbeat on {s['esp32_port']} in {wait:g} s")
    note = "" if beat > 0 else " (heartbeat time not decided yet)"
    return Result("ESP32", OK, f"{len(beats)} heartbeat lines in {wait:g} s{note}")


def run(cfg: dict | None, fakes: dict | None = None) -> list[Result]:
    """All five checks. fakes: device -> a function returning a Result, for tests."""
    s, fakes = settings(cfg), fakes or {}
    checks = [("camera", check_camera), ("AI HAT+", check_hailo), ("IMU", check_imu), ("GPS", check_gps),
              ("ESP32", check_esp32)]
    return [fakes[name]() if name in fakes else fn(s) for name, fn in checks]


def verdict(results: list[Result]) -> str:
    if any(r.status == FAIL for r in results):
        return "FAIL"
    if all(r.status == OK for r in results):
        return "PASS"
    return "PASS (some devices not checked yet)"


def as_json(results: list[Result]) -> dict:
    return {"checked_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "result": verdict(results),
            "devices": [asdict(r) for r in results]}


FAULT_MODULE = {"camera": "camera", "AI HAT+": "detector", "IMU": "imu", "GPS": "gps", "ESP32": "ultrasonic"}


def record_faults(conn, session_id: int, results: list[Result], now_text: str) -> int:
    """Every FAIL as a faults row (detected_by self_test). Returns how many."""
    n = 0
    for r in results:
        if r.status == FAIL:
            conn.execute("""INSERT INTO faults (session_id, module, fault_type, detected_by, detected_at,
                                                user_notified, message)
                            VALUES (?, ?, 'self_test_failed', 'self_test', ?, 'none', ?)""",
                         (session_id, FAULT_MODULE.get(r.device, r.device), now_text, f"{r.device}: {r.detail}"))
            n += 1
    conn.commit()
    return n


# ---------- made-up devices, for the laptop ----------

class _FakeDai:
    class Device:
        @staticmethod
        def getAllAvailableDevices():
            return ["OAK-D-Lite"]


class _FakeBus:
    def __init__(self, bus):
        pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def read_byte_data(self, addr, reg):
        return MPU6050_ID


class _FakeSmbus:
    SMBus = _FakeBus


class _FakePort:
    LINES = {"gps": [b"$GPRMC,120000.00,V,,,,,,,301126,,,N*7A\r\n", b"$GPGGA,120000.00,,,,,0,00,99.99,,,,,,*66\r\n"],
             "esp32": [b"HB 1\n", b"HB 2\n"]}

    def __init__(self, port, baud, timeout=None):
        self.lines = list(self.LINES["gps" if "gps" in port else "esp32"])

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def readline(self):
        return self.lines.pop(0) if self.lines else b""


class _FakeSerial:
    Serial = _FakePort


def demo_results() -> list[Result]:
    """Every device answering, the GPS without a fix: what the Pi should print."""
    tick = iter(range(10_000))
    clock = lambda: next(tick) * 0.5
    s = dict(DEFAULTS, gps_port="demo-gps", esp32_port="demo-esp32", esp32_heartbeat_s=1, timeout_s=2)
    return [check_camera(s, _FakeDai), check_hailo(s, exists=lambda p: True), check_imu(s, _FakeSmbus),
            check_gps(s, _FakeSerial, clock), check_esp32(s, _FakeSerial, clock)]
