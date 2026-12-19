\# How to try the voice module



You need: a laptop with a microphone and headphones (stereo is easier to hear with headphones),

Python 3.10 or newer, and internet only for the first run (the speech model, about 500 MB, downloads once).



\## Install

```

pip install faster-whisper sounddevice scipy numpy gTTS pygame

```



\## Run (from this folder)

```

python demo.py

```

Press `1` or `2` to hear a hazard from the left or the right. Press Enter and say a command in Arabic:

\- "إيه قدامي" : says what is ahead (fake data: a pole on the left, a person on the right)

\- `3` then say "أنا بخير" : fall alarm, then cancel it

\- say "اتصل بالإسعاف" : it asks to confirm, then say "نعم" (no real call is made)

\- press `1`, then say "ليه" : explains the last alert



\## Tests without a microphone

```

python test\_commands.py

python test\_wellbeing.py

python test\_ahead.py

python test\_first\_run.py

```



The audio files are included, so no internet is needed to play them.

Results and limits are in `README.md`. What this module needs from the others is in `INTERFACE.md`.

The Piper offline voice is optional: the model file (63 MB) is not included.

