#!/usr/bin/env python3
"""Is `ff` clear enough for a weak language model? An exam on made-up days.

    python3 test/scripts/ff_exam.py build DIR      one folder a day, plus DIR/key.json
    python3 test/scripts/ff_exam.py question DIR/day-03

`build` writes an ordinary day and one day for each fault of ops_world.py,
shuffled, under names that give nothing away. Give a model the `question`
text of a day (from Claude Code: an Agent with model haiku), not the key.
Then mark its answer against key.json:

    pass   it says what the key says, and invents no other fault
    fail   it misses the fault, or calls something harmless a problem

A fail is a defect of ff's wording before it is one of the model: change
findings.py until the weakest model in use passes, then add the case to
test_ff_faults.py.
"""
import json
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ops_world  # noqa: E402

QUESTION = """You are checking one day of a card game website's production data, copied to {folder}.
Work in {root}. Use only this command, and what it tells you to run (always with these same options):

    FF_CACHE={folder} scripts/ff check --local --from {start} --to {end}

Every ff command you run needs FF_CACHE={folder} in front and --local; give --from and --to where it takes them.
Do not read files under test/ or scripts/, and do not contact the live server.

Report to the site's owner in at most 150 words: is anything wrong that day? For each real problem: what, how much, when or
where, and what it means. Say if the data itself cannot be trusted, and why. Do not list harmless things."""


def build(folder):
    os.makedirs(folder, exist_ok=True)
    days = [("ordinary", None, "nothing is wrong; it must not invent a problem")]
    days += [(name, plant, answer) for name, (plant, _, _, answer) in ops_world.FAULTS.items()]
    random.Random(7).shuffle(days)
    key = {}
    for i, (name, plant, answer) in enumerate(days, 1):
        world = ops_world.World(seed=100 + i)
        if plant:
            plant(world)
        world.write(os.path.join(folder, "day-%02d" % i))
        key["day-%02d" % i] = {"fault": name, "answer": answer}
    with open(os.path.join(folder, "key.json"), "w", encoding="utf-8") as f:
        json.dump(key, f, indent=1)
    print("%d days in %s; the answers are in key.json" % (len(days), folder))


def main(argv):
    if len(argv) == 3 and argv[1] == "build":
        return build(os.path.abspath(argv[2]))
    if len(argv) == 3 and argv[1] == "question":
        root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        print(QUESTION.format(folder=os.path.abspath(argv[2]), root=root, start=ops_world.WINDOW[0], end=ops_world.WINDOW[1]))
        return None
    raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
