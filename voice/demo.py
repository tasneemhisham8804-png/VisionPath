# Demo: talk to the voice module. Say a command and hear the answer.
# Press Enter to speak a command, or type a number to fake an alert.

import sounddevice as sd
from scipy.io.wavfile import write
from faster_whisper import WhisperModel

import grammar
import commands
from output_manager import OutputManager, EMERGENCY, HAZARD, SYSTEM
from commands import CommandHandler

RATE = 16000
SECONDS = 4

# the hint: all the phrases the recognizer should expect
hint = " ".join(text for _, text, _ in grammar.GRAMMAR + grammar.EXTRA)

# the laptop needs a few seconds to understand speech, so the demo waits longer for "yes"
commands.CONFIRM_SECONDS = 20

print("loading the speech model (the first time it downloads, this can take a while)...")
model = WhisperModel("small", device="cpu", compute_type="int8")
manager = OutputManager()


def fake_things():
    # what the camera would see: (alert id, side)  side -1 = left, +1 = right
    return [("pole", -0.8), ("person", 0.6)]


handler = CommandHandler(
    manager, lang="ar",
    on_cancel_fall=lambda: print("*** fall alarm cancelled ***"),
    on_call_ambulance=lambda: print("*** CALLING AMBULANCE (fake, no real call) ***"),
    on_wellbeing_ok=lambda: print("*** wellbeing OK ***"),
    on_whats_ahead=fake_things,
)


def listen():
    audio = sd.rec(SECONDS * RATE, samplerate=RATE, channels=1, dtype="int16")
    sd.wait()
    write("demo_input.wav", RATE, audio)
    segments, info = model.transcribe("demo_input.wav", language="ar",
                                      initial_prompt=hint, vad_filter=True)
    return " ".join(s.text for s in segments).strip()


print()
print("Commands you can say (Arabic): ابدأ / وقف / كرر / ساعدني / اتصل بالإسعاف / أنا بخير / ليه / إيه قدامي")
print("Enter = speak a command (you have 4 seconds)")
print("1 = pole on the left   2 = person on the right   3 = fall alarm   4 = 'Are you OK?'   q = quit")

while True:
    key = input("> ").strip().lower()
    if key == "q":
        break
    elif key == "1":
        handler.alert("pole", HAZARD, -0.8)
    elif key == "2":
        handler.alert("person", HAZARD, 0.8)
    elif key == "3":
        handler.alert("fall_alarm", EMERGENCY, 0.0)
    elif key == "4":
        handler.alert("are_you_ok", SYSTEM)
    else:
        print("speak now...")
        heard = listen()
        print("heard:", heard)
        print("command:", handler.handle_heard(heard))
    manager.wait_until_done()