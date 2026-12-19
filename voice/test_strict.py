# Test: the question "are you OK?" must not cancel a fall alarm

from output_manager import OutputManager, EMERGENCY
from commands import CommandHandler

manager = OutputManager()
cancelled = []
handler = CommandHandler(manager, lang="ar", on_cancel_fall=lambda: cancelled.append(1))

print("1) fall alarm, then the QUESTION 'are you OK?'  (must NOT cancel the alarm)")
handler.alert("fall_alarm", EMERGENCY)
manager.wait_until_done()
print("  intent:", handler.handle_heard("هل انت بخير"))
manager.wait_until_done()
print("  alarm cancelled:", len(cancelled) > 0, "(should be False)")

print("2) then the real answer 'أنا بخير'  (must cancel)")
print("  intent:", handler.handle_heard("أنا بخير"))
manager.wait_until_done()
print("  alarm cancelled:", len(cancelled) > 0, "(should be True)")

print("done")