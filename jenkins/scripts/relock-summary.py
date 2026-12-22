#!/usr/bin/env python3
"""relock-summary.py <image> <old lock.json> <new lock.json>: the package versions that moved between two apko lock
files of an image, one line each: "<image>: <package> <old> -> <new>", "<image>: <package> (new) <version>" or
"<image>: <package> (removed) <version>". Nothing when no version moved (checksums alone do not count). The values
go into a commit message and a Markdown code block: control characters and backticks are dropped."""
import json
import re
import sys


def safe(value: object) -> str:
    return re.sub(r"[\x00-\x1f\x7f-\x9f`]", "", str(value)) or "-"


def packages(path: str) -> dict[str, str]:
    with open(path) as f:
        data = json.load(f)
    return {safe(p["name"]): safe(p["version"]) for p in (data.get("contents") or {}).get("packages") or []}


def main() -> None:
    if len(sys.argv) != 4:
        sys.exit("usage: relock-summary.py <image> <old lock.json> <new lock.json>")
    image, old, new = safe(sys.argv[1]), packages(sys.argv[2]), packages(sys.argv[3])
    for name in sorted(old.keys() | new.keys()):
        a, b = old.get(name), new.get(name)
        if a == b:
            continue
        if a is None:
            print(f"{image}: {name} (new) {b}")
        elif b is None:
            print(f"{image}: {name} (removed) {a}")
        else:
            print(f"{image}: {name} {a} -> {b}")


if __name__ == "__main__":
    main()
