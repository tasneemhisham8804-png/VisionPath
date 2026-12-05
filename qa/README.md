# qa

Owner: Yasmin Sherif Mohamed (QA and field testing). Week 3 of the team plan.

## Regression gate

A change that makes the numbers worse cannot be merged. On every push and pull request, GitHub runs `python -m qa.gate` (`.github/workflows/regression-gate.yml`). It replays the benchmark sessions through the datalogger and compares the numbers with `qa/baseline.json`. If one got worse, the check turns red and the table on the checks page shows which.

```
python -m qa.gate            # run it on your laptop before you push
python -m qa.gate --update   # accept today's numbers as the new baseline
```

Use `--update` only when a change is meant to move a number, and say why in the commit message. Numbers above their target never become the baseline.

## What fails the gate

| Number | Fails when |
|---|---|
| p95 latency | it rises by more than 10% (+1 ms), or goes above the target in `config/visionpath.toml` (300 ms) |
| Logged messages | fewer than the baseline: a change lost messages |
| Skipped messages | more than the baseline: a change broke the message format |
| Alerts, obstacles, black box snapshots | fewer than the baseline |
| Recall | drops by more than 0.02 |
| False alerts per 10 minutes | rise by more than 0.2 |

## Benchmarks

| Benchmark | What it is |
|---|---|
| `stub_10fps` | The 60 s stub scenario at 10 frames per second, with a near miss |
| `stub_30fps` | The same at 30 frames per second |
| `stub_fault` | The 10 fps scenario plus a system fault at 50 s |
| `qa/benchmarks/*.jsonl` | Real walk recordings, added from round 1 of the benchmark routes |

Today the benchmarks are recordings of the stub, so the gate guards the logging chain and the latency numbers it reports. When the detection, tracking and risk code joins the repository, its replay runs here too. Recall and false alerts are checked once the walk recordings come with ground truth; the rules for them are already in place.

## Fault injection (Week 5)

```
python -m qa.faults          # break a recording on purpose and check what happens, row by row
```

It walks the degraded modes table of the TDR (section 7). For each failure it changes a recorded session the way the real fault would, then checks what exists today:

- **The health watch** (`qa/health.py`) notices the failure as the table's "Detected by" column says: camera down after 0.5 s without a frame, ultrasonic down when silent or frozen (the same reading sent again and again), a detection module down after 1 s.
- **The datalogger and the black box** keep working: the other sensors are still logged, broken messages are counted and skipped, the black box file stays in time order, a system fault saves a fault snapshot.
- **The regression gate** fails a stage that gets slower.
- **The bus** can restart mid-session: the logger reconnects by itself.

The system's own behaviour in each mode (ultrasonic only, earlier alerts, the outbox, the fail-safe buzzer...) belongs to modules that are not in the repository yet. Those rows are skipped in the tests and say who they wait for; they turn into real checks as each module arrives.

The same checks run in CI on every push, through `tests/test_fault_injection.py`.

Since the device status history (Pi part 2), two more rows have a check: **No internet** (an unreachable backend is saved as `internet` 0) and **Overheating** (the Pi's throttle flag is read and saved, with the temperature). The system's behaviour in those rows (the offline queue, lower FPS) still waits.

## Walk test report (Week 6)

The numbers of a walk test (or a route round), from the paper field testing sheets and the device database.

```
python -m qa.walk_report --demo                                   # made-up walk test, changes nothing
python -m qa.walk_report --new D:\GRADUATION\walk_test_1          # a folder with the 2 empty sheets
python -m qa.walk_report D:\GRADUATION\walk_test_1 --round wt1    # the report
```

1. Before the walk test: `--new` makes `walk_log.csv` and `labels.csv`, one per paper sheet (pages 7 and 8).
2. After it: copy the paper into them in Excel. Format the time columns as **Text** first, so Excel keeps `2:40` as it is. Save as CSV.
   * `walk_log.csv`: one line per walk. `session` is the session number the datalogger printed. `minutes_walked` can stay blank: it then comes from the database.
   * `labels.csv`: one line per hazard on the video (`type` = `hazard`) and one per false alert (`type` = `false_alert`). `result` can stay blank: Hit when `alert_at` is at or before `reached_2m_at`, Late when after, Miss when there is no `alert_at`.
3. Copy the device database from the Pi (`data/visionpath.db`) to the same place on the laptop, or give it with `--db`.
4. Run the report with the round: `wt1`, `wt2` (walk tests) or `r1`, `r2`, `r3` (route rounds).

It writes `report.md` in the folder (targets, each route, each walk, and every miss, late alert and false alert to check on the video) and puts one row per route plus an `All` row in `dashboard/walk_results.csv`. Running it again replaces those rows, it never doubles them. `--no-dashboard` leaves the dashboard alone.

| Target | How it is worked out |
|---|---|
| R2 recall >= 0.90 | Hits / (Hits + Late + Misses), high-risk hazards only |
| R4 <= 2 false alerts per 10 min | False alerts / minutes walked x 10 |
| R1 p95 <= 300 ms | p95 of the slowest stage, all the walks' sessions together |
| R13 collisions | Counted here, compared with the cane alone in Week 10 |

R2 and R4 are proposals until Dr Khaled approves the evaluation methodology. Exit code: 0 every measured target met, 1 one not met, 2 a problem in the sheets (the message says which file and line).

## End-to-end check (Week 8)

Everything in this branch working together, from the first message to the last.

```
python -m qa.e2e                                  # laptop: two made-up walks through the whole chain
python -m qa.e2e --db data/visionpath.db          # Pi: check the last real session
python -m qa.e2e --db data/visionpath.db --session 12
```

On the laptop, two walks of the same route (the stub sensor stream with a pedestrian and a near miss, plus four fixed landmarks) go through 9 steps: datalogger, latency report (R1), black box, Rerun viewer, dashboard, landmark memory, familiar route, wellbeing check (saved in the walk's session) and the walk test report. Every step must say `ok`.

On the Pi, `--db` checks a session recorded with the real sensors:

| Step | Passes when |
|---|---|
| Session | The session ended (stop the datalogger first) |
| Every stage sent messages | detection, fusion, tracking, risk and output all logged latency rows |
| Latency (R1) | p95 of the slowest stage within the target |
| Alerts reach the output | Every alert got a vibration or voice command |
| Black box on the real sensors | Every snapshot file exists, holds camera and ultrasonic messages, and the camera is not `replay` |

The database can also be copied to the laptop with its `blackbox` folder next to it: the files are found by name.

## On the Pi (Week 8)

1. Start the bus, the modules and the datalogger (`python -m datalogger.bus`, then `python -m datalogger.run`).
2. In another terminal: `python -m wellbeing.live` (the wellbeing check on the bus).
3. Walk, and get close to an obstacle once, so a near miss saves a black box file. Stop the datalogger with Ctrl+C.
4. `python -m qa.e2e --db data/visionpath.db`: all 5 steps `ok`.
5. `python -m landmarks.bench --backend chroma` (after `pip install chromadb`): the landmark store's speed on the Pi.

## QA matrix (Week 9)

Every test in one table, and whether it passed on the laptop and on the device.

```
python -m qa.matrix          # print the matrix, save qa/matrix/matrix.md and qa/matrix/matrix.csv
```

| Part | Rows | Where the laptop result comes from |
|---|---|---|
| A. Degraded modes (TDR section 7) | 9 | Fault injection (`qa/faults.py`) |
| B. Robustness of what exists today | 6 | Fault injection (`qa/faults.py`) |
| C. Hard scenes | 6 | Recordings from the device in `qa/hard_scenes/` (see its README) |
| D. Wellbeing check | 11 | The 11 cases (`wellbeing/cases.py`) |

The device column is typed by hand after the same test on the real device, in `qa/matrix/device_results.csv` (Excel): `result` = pass or fail (نجح or فشل also work), `date`, `tester`, `notes`. The matrix adds new lines to that sheet by itself and never changes a filled line.

| Result | Meaning |
|---|---|
| PASS | Passed on the device (and not failed on the laptop) |
| LAPTOP | Passed on the laptop, not tested on the device yet |
| WAIT | Nothing to run yet: `matrix.md` says what it waits for |
| FAIL | Failed on the laptop or on the device |

Exit code 1 when a row fails. `--no-save` only prints.

## Recording the bus (Week 9)

```
python -m qa.record qa/hard_scenes/C1_dark.jsonl                 # on the Pi, until Ctrl+C
python -m qa.record qa/hard_scenes/C1_dark.jsonl --duration 60
```

Writes every bus message to a `.jsonl` file: a hard scene for the matrix, a benchmark route for the regression gate (`qa/benchmarks/`), or anything to replay later with `python -m datalogger.run --from-file`.

## User test, R13 (Week 10)

Is the cane with the device better than the cane alone? R13 (TDR): fewer collisions with the cane and the device than with the cane alone, and SUS >= 68.

```
python -m qa.user_test --demo                                           # made-up user test, changes nothing
python -m qa.user_test --new D:\GRADUATION\user_test --participants 10   # the 4 sheets
python -m qa.user_test D:\GRADUATION\user_test                          # the report
```

1. **Before the first participant:** `--new` makes the 4 sheets. Set up the course, a mix of ground and overhead obstacles, and write it down in `course.csv` with a photo and the measurements of each obstacle. The course never changes after that.
2. `participants.csv` already says who starts with what (`first`): half start with the cane alone, half with the device, at random (`--seed` makes the same order again). Fill `consent` and `cane_training` (every participant gets a cane familiarization session first).
3. **During the test:** `trials.csv` has two lines per participant, in their order. Fill `collisions` (and `minutes`) after each walk. After the walk with the device, the participant answers the 10 SUS statements (1 = strongly disagree, 5 = strongly agree) and they go in `sus.csv`.
4. **After it:** run the report. It writes `report.md` and `collisions.svg` (one line per participant, from the cane alone to the cane + device) in the folder.

| Number | How it is worked out |
|---|---|
| Collisions | Per participant: cane alone minus cane + device. Mean with its 95% confidence interval (t). **Met** when the whole interval is above 0, **fewer, but not sure yet** when the mean is above 0 but the interval reaches 0 |
| Sign test | How many had fewer, more or the same with the device, and the exact two-sided p |
| Order | First walk minus second walk: how much people learn the course, which the balanced order cancels |
| SUS | Standard scoring: odd items (answer - 1), even items (5 - answer), the sum x 2.5, from 0 to 100. Mean with its 95% interval; met at 68 or more |

The SUS statements (Brooke, 1996), with "the device" for "the system". A validated Arabic version exists (AlGhannam et al., 2018); use the wording Dr Khaled approves.

1. I think that I would like to use the device frequently.
2. I found the device unnecessarily complex.
3. I thought the device was easy to use.
4. I think that I would need the support of a technical person to be able to use the device.
5. I found the various functions in the device were well integrated.
6. I thought there was too much inconsistency in the device.
7. I would imagine that most people would learn to use the device very quickly.
8. I found the device very cumbersome to use.
9. I felt very confident using the device.
10. I needed to learn a lot of things before I could get going with the device.

Exit code: 0 R13 met, 1 not met or not sure yet, 2 a problem in the sheets (the message says which file and line).

## Progress across the 3 route rounds (Week 10)

```
python -m qa.progress          # qa/progress/progress.svg and progress.md
python -m qa.progress --demo   # made-up rounds, in a temporary folder
```

Round 3 of the benchmark routes goes through the walk test report like rounds 1 and 2 (`python -m qa.walk_report FOLDER --round r3`). Then `qa.progress` draws the same routes across Week 5, Week 8 and Week 10: recall (R2), false alerts per 10 min (R4), p95 latency (R1) and collisions, with the targets as dashed lines. All the routes together are the bold line. Hover a point to see its value.

