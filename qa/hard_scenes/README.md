# Hard scenes (Week 9)

Part C of the QA matrix (`python -m qa.matrix`). The camera and its depth are weakest in these scenes (TDR, known limitations and risk K3), so each one gets a recorded test on the device. Talal tests them with Yasmin; the dark and glare recordings are made with Malak Emad.

| ID | Scene | Why it is hard | Must happen |
|---|---|---|---|
| C1 | Darkness (night street, dim corridor) | The camera and the depth get weak | Alert before the walker reaches 2 m |
| C2 | Glare (sun or headlights into the camera) | The camera is blinded | Alert before the walker reaches 2 m |
| C3 | Glass door or shop window | The depth is wrong on glass | Alert before the walker reaches 2 m |
| C4 | Plain wall or shiny floor | The depth fails on surfaces without texture | Alert before the walker reaches 2 m |
| C5 | Rain or fog | Lower confidence, so the alert should come a little earlier | Alert before the walker reaches 2 m |
| C6 | Object closer than 40 cm | No depth that close: ultrasonic only | Alert within 1 s of the object appearing |

## How to record one scene

1. On the Pi, start the bus, the datalogger and the team's modules as usual.
2. In one more window on the Pi: `python -m qa.record qa/hard_scenes/C1_dark.jsonl`. Start a stopwatch on the phone at the same moment.
3. The walker (blindfolded, with the cane and a spotter) walks towards the obstacle in that scene.
4. The spotter writes down the stopwatch time when the walker reached 2 m from the obstacle (for C6: when the object appeared, plus 1 s), and whether the device warned in time.
5. Ctrl+C in the recorder window. Copy the file to the laptop, into this folder.

## Then on the laptop

1. Open `labels.csv` in Excel and fill the scene's line: `file` (for example `C1_dark.jsonl`) and `must_alert_by` (the time from step 4, like `0:42` or `42`).
2. Open `qa/matrix/device_results.csv` and fill the scene's line: `result` (pass or fail, from the spotter's paper), `date`, `tester`, `notes`.
3. Run `python -m qa.matrix`. The scene's Laptop column replays the recording (no crash) and checks that the first alert came by `must_alert_by`.

The recordings work everywhere else too: `python -m datalogger.run --from-file`, the Rerun viewer, and `qa/benchmarks/` for the regression gate.
