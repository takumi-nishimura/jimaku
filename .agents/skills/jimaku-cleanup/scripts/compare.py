"""Compare complete Jimaku review streams without printing meeting text."""

import argparse
import json
import math
from pathlib import Path


def read_rows(path: Path) -> dict[int, dict]:
    rows = {}
    with path.open(encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            if not isinstance(row, dict):
                raise TypeError
            key = row.get("utterance")
            if type(key) is not int or key < 1 or key in rows:
                raise ValueError
            if not all(isinstance(row.get(k), str) for k in ("source", "text")):
                raise ValueError
            start, end = row.get("start"), row.get("end")
            if not all(
                type(x) in (int, float) and math.isfinite(x) for x in (start, end)
            ):
                raise ValueError
            if not 0 <= start <= end:
                raise ValueError
            rows[key] = row
    if not rows:
        raise ValueError
    return rows


def compare(before: Path, after: Path) -> dict:
    left, right = read_rows(before), read_rows(after)
    if left.keys() != right.keys():
        raise ValueError
    changed = []
    for key in sorted(left):
        a, b = left[key], right[key]
        if any(a[field] != b[field] for field in ("start", "end", "source")):
            raise ValueError
        if a["text"] != b["text"]:
            changed.append(key)
    return {
        "total": len(left),
        "changed": len(changed),
        "newly_empty": [key for key in changed if not right[key]["text"]],
        "restored_from_empty": [key for key in changed if not left[key]["text"]],
        "changed_ids": changed,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    try:
        result = compare(args.before, args.after)
    except (ValueError, TypeError, OSError, OverflowError):
        parser.error("Expected nonempty, matching, complete review JSONL streams.")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
