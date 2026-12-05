# QA matrix (Week 9)

Made on 2026-12-05 with `python -m qa.matrix`. Device results typed: 0 of 32 (qa/matrix/device_results.csv).

| Result | Rows | Meaning |
|---|---|---|
| PASS | 0 | passed on the device |
| LAPTOP | 21 | passed on the laptop, not tested on the device yet |
| WAIT | 11 | nothing to run yet: see what it waits for |
| FAIL | 0 | failed on the laptop or on the device |

## A. Degraded modes (TDR section 7)

| ID | Test | Must happen | Laptop | Device | Result | Details | Waits for |
|---|---|---|---|---|---|---|---|
| A1 | Camera down: No frames for 0.5 s -> Ultrasonic only | Ultrasonic only. The user perceives: Fault pattern and voice notice | PASS | - | **LAPTOP** | detected at 20.4 s, back at 25 s; ultrasonic kept logging; a system_fault alert saves a fault black box file | the system's behaviour: fusion and risk (Tasneem), output (Baraa, Mostafa) |
| A2 | Camera IMU lost: No IMU samples -> No fall detection; caregiver notified | No fall detection; caregiver notified. The user perceives: Voice notice | WAIT | - | **WAIT** |  | an IMU message in the data contract (Tasneem), fall detection (Malak Ibrahim) |
| A3 | Low depth confidence: Confidence map -> Depth weight reduced | Depth weight reduced. The user perceives: Nothing unless sustained | WAIT | - | **WAIT** |  | fusion (Tasneem) |
| A4 | Ultrasonic down: ESP32 silent or frozen -> Camera only, earlier alerts | Camera only, earlier alerts. The user perceives: Voice notice | PASS | - | **LAPTOP** | detected at 30.402 s (silent); camera kept logging; detected at 30.402 s (frozen: the same reading repeated) | the system's behaviour: risk (Tasneem), output (Baraa, Mostafa) |
| A5 | Pi frozen or off: ESP32 heartbeat timeout -> Fail-safe buzzer only | Fail-safe buzzer only. The user perceives: Distinct system down pattern | WAIT | - | **WAIT** |  | ESP32 firmware bench test, R5 (Malak Emad) |
| A6 | No internet: Backend unreachable -> Outbox; retried until reconnected | Outbox; retried until reconnected. The user perceives: Nothing unless emergency | PASS | - | **LAPTOP** | an unreachable backend is saved as internet 0 in the device status | the system's behaviour: the offline queue (Yasmin, waits for the message format), backend (Abdelrahman) |
| A7 | Phone disconnected: Relay heartbeat lost -> Outbox retains events | Outbox retains events. The user perceives: Voice notice | WAIT | - | **WAIT** |  | app relay (Baraa), outbox (Abdelrahman) |
| A8 | Battery critical: INA226 -> Send location, clean shutdown | Send location, clean shutdown. The user perceives: Voice notice | WAIT | - | **WAIT** |  | power monitor (Malak Emad) |
| A9 | Overheating: Pi throttle flag or Hailo temperature -> Lower FPS | Lower FPS. The user perceives: Voice notice | PASS | - | **LAPTOP** | the throttle flag (vcgencmd) is read and saved in the device status, with the temperature | the system's behaviour: lower FPS (Tasneem), Hailo temperature (Malak Emad) |

## B. Robustness of what exists today

| ID | Test | Must happen | Laptop | Device | Result | Details | Waits for |
|---|---|---|---|---|---|---|---|
| B1 | A detection module crashes | no crash, and the problem is noticed | PASS | - | **LAPTOP** | detected at 10.938 s, stays down |  |
| B2 | Dropped frames (1 in 3) | no crash, and the problem is noticed | PASS | - | **LAPTOP** | no false alarm for short gaps; 400 of 600 frames logged |  |
| B3 | Broken messages (1 in 50) | no crash, and the problem is noticed | PASS | - | **LAPTOP** | 41 broken messages skipped and counted; the near miss was still saved |  |
| B4 | Repeated and out-of-order messages | no crash, and the problem is noticed | PASS | - | **LAPTOP** | no crash; the black box file is still in time order |  |
| B5 | A stage gets 300 ms slower | no crash, and the problem is noticed | PASS | - | **LAPTOP** | output 300 ms slower: p95 375 ms, the regression gate fails it |  |
| B6 | The bus process restarts | no crash, and the problem is noticed | PASS | - | **LAPTOP** | the logger reconnected by itself in 0.2 s, then got 299 of 299 messages |  |

## C. Hard scenes (recordings from the device)

| ID | Test | Must happen | Laptop | Device | Result | Details | Waits for |
|---|---|---|---|---|---|---|---|
| C1 | Darkness (night street, dim corridor) | alert before the walker reaches 2 m (hard because the camera and the depth get weak) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |
| C2 | Glare (sun or headlights into the camera) | alert before the walker reaches 2 m (hard because the camera is blinded) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |
| C3 | Glass door or shop window | alert before the walker reaches 2 m (hard because the depth is wrong on glass) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |
| C4 | Plain wall or shiny floor | alert before the walker reaches 2 m (hard because the depth fails on surfaces without texture) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |
| C5 | Rain or fog | alert before the walker reaches 2 m (hard because lower confidence, so the alert should come a little earlier) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |
| C6 | Object closer than 40 cm | alert within 1 s of the object appearing (hard because no depth that close: ultrasonic only) | WAIT | - | **WAIT** |  | a recording on the device (Talal with Yasmin; dark and glare with Malak Emad) |

## D. Wellbeing check: the 11 cases

| ID | Test | Must happen | Laptop | Device | Result | Details | Waits for |
|---|---|---|---|---|---|---|---|
| D1 | Still 15 min, says "I'm okay" | okay by voice, asked 1x | PASS | - | **LAPTOP** | got: okay by voice, asked 1x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D2 | Still 15 min, answers with a short press | okay by button, asked 1x | PASS | - | **LAPTOP** | got: okay by button, asked 1x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D3 | No answer to both questions | caregiver told, asked 2x | PASS | - | **LAPTOP** | got: caregiver told, asked 2x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D4 | No answer to the first question, okay to the second | okay by voice, asked 2x | PASS | - | **LAPTOP** | got: okay by voice, asked 2x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D5 | Falls while the question is playing | fall flow takes over, asked 1x | PASS | - | **LAPTOP** | got: fall flow takes over, asked 1x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D6 | Walks away instead of answering | caregiver told, asked 2x | PASS | - | **LAPTOP** | got: caregiver told, asked 2x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D7 | Still 14 min, then walks: no question | no question | PASS | - | **LAPTOP** | got: no question | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D8 | Still 20 min in quiet hours (23:00-07:00): no question | no question | PASS | - | **LAPTOP** | got: no question | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D9 | A danger alert during the question: asked again, then okay | okay by voice, asked 2x | PASS | - | **LAPTOP** | got: okay by voice, asked 2x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D10 | Says something else ("repeat"), not "I'm okay" | caregiver told, asked 2x | PASS | - | **LAPTOP** | got: caregiver told, asked 2x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |
| D11 | The caregiver set 30 min: no question at 15, asked at 30 | okay by button, asked 1x | PASS | - | **LAPTOP** | got: okay by button, asked 1x | live on the device: motion (Mariam), voice (Mostafa), buttons (Malak Emad), fall (Malak Ibrahim) |

