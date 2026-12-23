#!/usr/bin/env python3
"""Generate the picker catalog from Unicode emoji-test.txt (UTS #51)."""
import argparse
import pathlib
import re

GROUPS = {
    "Smileys & Emotion": "smileys", "People & Body": "people",
    "Animals & Nature": "animals", "Food & Drink": "food",
    "Travel & Places": "travel", "Activities": "activities",
    "Objects": "objects", "Symbols": "symbols", "Flags": "flags",
}

def generate(source):
    group = None
    rows = []
    for line in source.splitlines():
        if line.startswith("# group: "):
            group = GROUPS.get(line.removeprefix("# group: "))
        if group is None:
            continue
        match = re.fullmatch(r"([0-9A-F ]+)\s*; fully-qualified\s*# \S+ E[0-9.]+ (.+)", line)
        if match:
            glyph = "".join(chr(int(code, 16)) for code in match[1].split())
            name = match[2]
            assert "\t" not in name
            rows.append(f"{group}\t{glyph}\t{name}")
    assert len(rows) > 3000, "Incomplete Unicode emoji test data"
    return "\n".join(rows) + "\n"

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("output", type=pathlib.Path)
    args = parser.parse_args()
    args.output.write_text(generate(args.source.read_text(encoding="utf-8")), encoding="utf-8")
