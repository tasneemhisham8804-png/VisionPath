# VisionPath: Voice, NLP and Audio module

Owner: Mostafa Mohamed Mostafa. Status written on 19 Dec 2026 (week 12 of 12).

This module listens to the user (Arabic and English commands), and talks back with
fixed alert sentences, short sounds (earcons) and stereo placement (louder on the side of the hazard).
Everything runs on the device. No internet is needed while using it.

All measurements below were made on **my laptop, in a quiet room, with 4 speakers**
(s01 is me, s02 to s04 are volunteers). Nothing was measured on the Raspberry Pi yet.
The command grammar reached 92% on these 4 speakers (target R14: 90%), but this is a small test,
see the limits under the results.

## What works today

| Part | Status |
|---|---|
| Speech recognition (faster-whisper small, int8, CPU) with Arabic forced and a hint of the expected phrases | works on the laptop |
| Fixed command grammar (16 phrases) plus extra commands | works |
| 45 alert sentences in Arabic and English, played as pre-made audio files | works |
| 5 earcons (info, warning, danger, fault, ok), all under 200 ms | works |
| Stereo: sound is louder on the side of the hazard | works (tested on the laptop only) |
| Output manager with 4 priority levels (emergency, hazard, system, info) | works, a higher level interrupts a lower one |
| "I'm OK" cancels the fall alarm and answers the wellbeing question | works |
| Ambulance call needs a spoken "yes". Silence (8 s) or anything unclear cancels it | works |
| "Why?" explains the last alert with one sentence (15 sentences) | works, sentences are my proposal |
| "What's ahead?" says up to 3 things, from a function given by the pipeline | works with fake data only |
| First run guided by voice | framework and sentences are my proposal, tested with a fake hotspot |
| Offline voice (Piper, Arabic voice ar_JO-kareem-medium) | tested, see limits |

## Not done yet

- Any measurement on the Raspberry Pi (CPU load, real latency).
- More speakers. I have 4 (2 women, 2 men), so the 92% is not a result for a varied group of people.
- Measuring false accepts: how often speech that is not a command is taken as a command.
- English recognition accuracy is not measured.
- The real headphones, USB sound card and clip-on microphone were not used. Only the laptop.
- Connecting the output manager to vibration (the hook exists, it is not connected).
- CPU budget agreed with Tasneem and Mariam.
- Final reason codes (waiting for the team). The "Why?" sentences use my proposed list in `INTERFACE.md`.
- The real first run script (hotspot steps) from the team.
- Test with real users, including a blindfolded first run.

## Measured results

### Command grammar (16 phrases, 4 speakers, one recording per phrase, quiet room)

**59 of 64 recognised (92%).** Target is 90% or more. It is reached on this small test.

| Speaker | Recognised |
|---|---|
| s01 (me, used while building the grammar) | 13 / 16 |
| s02 (man, volunteer) | 16 / 16 |
| s03 (woman, volunteer) | 15 / 16 |
| s04 (woman, volunteer) | 15 / 16 |

The 3 volunteers, who were not used to build the grammar, got 46 of 48 (96%).
Phrases that failed most: "قف" (2 of 4 correct). Others missed once: "ابدأ", "يلا بينا", "كرر".
The 4 long sentences that were also recorded are not counted (they are not commands).
The older matching method (plain substring) got 53 of 64, so the whole-word matching helped.
Details are in `measure_grammar.txt` (all speakers) and `measure_grammar_s01.txt` (my first run).

How it is counted: a phrase counts as recognised if the whole phrase is found inside what Whisper heard.
For example "اتصل بالإسعاف" counted as correct when Whisper heard "لف شمال، اتصل بالإسعاف".
Results change a little between runs (I saw 12 or 13 of 16 for s01), because Whisper is not fully repeatable.

**Why 92% should not be over-trusted:**
- Only 4 speakers and one recording each, so one miss changes the result a lot.
- The recognizer is given a hint with the expected phrases, so it is easier than open speech.
- Quiet room only. In real street noise the results were much lower (table below).
- Several recordings were too loud (clipped), and one phrase of s02 was kept by mistake.
- I did not measure false accepts. This matters most for the ambulance command, which is why it always needs a spoken "yes" after the question.

### Effect of the hint and VAD (20 recordings, run on 13 Oct)

| Setting | Recognised |
|---|---|
| no hint | 0 / 20 |
| hint | 13 / 20 |
| hint + VAD | 14 / 20 |

The hint (a short text with the expected phrases) was needed. Without it Whisper wrote other words.

### Real street noise (20 recordings, `measure_noise.py`, laptop)

| Condition | Recognised | Average time per recording |
|---|---|---|
| clean | 14 / 20 | 3.2 s |
| 20 dB | 10 / 20 | 2.17 s |
| 10 dB | 10 / 20 | 1.93 s |
| 5 dB | 9 / 20 | 2.1 s |

The first row also includes loading time, so its time is higher.
These times are on a laptop CPU. The Raspberry Pi will be slower and I do not know by how much.

### Offline voice (Piper)

Making one short Arabic sentence took 0.45 s, then 0.25 s, then 0.21 s on the laptop.
Alerts are made once as files, so the device only plays files at run time.

## Limits to know

- The Piper Arabic voice is **Jordanian, not Egyptian**. It was understandable in my listening test, but no other person tested it.
- Sound playback today uses the files made with gTTS (`audio/ar`, `audio/en`). Piper files (`audio/ar_piper`) were made for the first 36 alerts and are not connected to playback yet.
- gTTS needs internet **once**, to make the files. After that nothing needs internet.
- Short earcons were not heard on my laptop sound device until I kept the output stream open with a very quiet noise. This is done in `audio_out.py`.
- The ambulance question can be answered by the wrong word if Whisper mishears. The call needs a clear "yes" ("نعم" or "أيوه"), and anything else cancels.
- Seen in testing: the question "هل أنت بخير؟" was accepted as "أنا بخير" (similarity 0.75) and cancelled a fall alarm. Fixed: "I'm OK", "yes" and the ambulance command now need a match of 0.85 or more, otherwise the answer is "not understood" (`test_strict.py`). On my recordings the rule rejected 0 of 4 ambulance matches. "I'm OK" and "yes" are not in the recorded set, so the rule was not measured on real recordings of them. This fixes one case found by chance. It is not a measurement of false accepts.

## How to run

```
pip install faster-whisper sounddevice scipy gTTS pygame piper-tts
cd voice
python generate_alerts.py          # makes the audio files (needs internet once)
python generate_earcons.py
```

The Piper voice file is not in git (63 MB). Download `ar_JO-kareem-medium.onnx` and its `.json`
from the rhasspy/piper-voices page on Hugging Face into `voice/piper_voice/`.

Tests (each one prints what it expects):

```
python test_commands.py     # fall alarm, why, ambulance yes / no / unclear / silence
python test_wellbeing.py    # "I'm OK" for the wellbeing question
python test_ahead.py        # "What's ahead?"
python test_first_run.py    # first run guided by voice
python measure_grammar.py   # recognition of the 16 phrases
python measure_noise.py     # recognition in street noise
```

## Files

| File | What it does |
|---|---|
| `alerts.py`, `reasons.py`, `first_run_phrases.py` | all fixed sentences (Arabic, English) |
| `generate_alerts.py`, `generate_alerts_piper.py`, `generate_earcons.py` | make the audio files |
| `audio_out.py` | stereo playback, earcons |
| `output_manager.py` | priorities, interrupts |
| `grammar.py` | command phrases and matching |
| `commands.py` | what each command does |
| `first_run.py` | first run guided by voice |
| `record_samples.py`, `import_volunteer.py` | collect Egyptian Arabic samples (with consent, speaker ID only) |
| `INTERFACE.md` | what this module needs from the other modules |

Voice recordings of volunteers are **not** in git (`voice/data/` is ignored). They are used only for this project.

## What I need from the team

1. Final reason codes (one sentence is written for each).
2. The CPU percentage I can use on the Pi.
3. The first run script with the hotspot steps.
4. Access to a Raspberry Pi for one measurement session.
5. Merge of the open pull requests.