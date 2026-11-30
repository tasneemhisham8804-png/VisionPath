# bootcheck

Owner: Yasmin Sherif Mohamed. Boot health check from the task list (Nov 26): "Write the boot health check for the camera, AI HAT+, IMU, GPS and ESP32."

```
python -m bootcheck --demo      # laptop: made-up devices that all answer
python -m bootcheck             # Pi: check the five devices, save data/boot_check.json
python -m bootcheck --record    # Pi: also save every failure as a fault (detected_by self_test)
```

| Device | Check | Library |
|---|---|---|
| camera (OAK-D-Lite) | found on USB | `depthai` |
| AI HAT+ | `/dev/hailo0` exists | none |
| IMU (MPU-6050) | WHO_AM_I (register 0x75) reads 0x68 on I2C bus 1 | `smbus2` |
| GPS (NEO-6M) | NMEA lines on its serial port; says if it has a fix (no fix is not a failure) | `pyserial` |
| ESP32 | a heartbeat line on its serial port within 3 heartbeats | `pyserial` |

Each device is `ok`, `FAIL`, `not set` (its port is blank in `config/visionpath.toml`) or `missing library`. Exit code 1 when a device fails.

## Waits for

| What | Who |
|---|---|
| The GPS and ESP32 serial ports (`gps_port`, `esp32_port` in `[boot_check]`) | Tasneem, when the devices are connected |
| How often the ESP32 sends a heartbeat, and what the line says (`esp32_heartbeat_s`, `esp32_heartbeat_text`) | Malak Emad |
| Running it at boot, before the modules (systemd) | Tasneem (Pi setup) |
