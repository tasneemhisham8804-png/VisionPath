# How many recognised commands does the strict rule reject? (uses measure_grammar.txt)

import re
import grammar
from commands import STRICT_INTENTS, STRICT_SCORE

total = 0
rejected = 0
for line in open("measure_grammar.txt", encoding="utf-8-sig"):
    m = re.search(r"heard:(.*?)\| matched: (\S+)", line)
    if not m:
        continue
    heard = m.group(1).strip()
    if m.group(2) == "None":
        continue
    result = grammar.match(heard)
    if result and result[1] in STRICT_INTENTS:
        total += 1
        if result[2] < STRICT_SCORE:
            rejected += 1
            print("rejected:", heard, "->", result)

print("important-command matches:", total, "| rejected by the strict rule:", rejected)