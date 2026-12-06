#!/usr/bin/env python3
"""Count SUPPORTED / PARTIAL / MISSING rows in docs/FEATURE_PARITY.md.

Prints the summary table for the top of that file. With --check, exits
non-zero if the table in the file is out of date.
"""
import re
import sys

PATH = "docs/FEATURE_PARITY.md"
STATUSES = ("SUPPORTED", "PARTIAL", "MISSING")


def summary(text):
    detail = text.split("## Detailed matrix", 1)[1]
    rows, total = [], [0, 0, 0]
    for section in re.split(r"^### ", detail, flags=re.M)[1:]:
        title, body = section.split("\n", 1)
        counts = [len(re.findall(rf"^\|.*\| {s} \|", body, flags=re.M)) for s in STATUSES]
        rows.append(f"| {title.strip()} | " + " | ".join(map(str, counts)) + " |")
        total = [a + b for a, b in zip(total, counts)]
    rows.append("| **Total** | " + " | ".join(f"**{n}**" for n in total) + " |")
    return rows


def main():
    text = open(PATH).read()
    rows = summary(text)
    print("\n".join(rows))
    if "--check" in sys.argv:
        missing = [r for r in rows if r not in text]
        if missing:
            print("\nsummary table is out of date:", *missing, sep="\n", file=sys.stderr)
            sys.exit(1)


if __name__ == "__main__":
    main()
