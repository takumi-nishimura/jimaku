"""Compare Java and Swift review output without logging any caption text."""

import argparse
import json
import subprocess
import sys
from pathlib import Path


def verify(rows, dictionary):
    if not rows:
        raise ValueError("Empty review stream")
    data = "".join(
        json.dumps({"source": r["source"], "dictionary": dictionary}) + "\n"
        for r in rows
    )
    proc = subprocess.run(
        [Path(__file__).resolve().with_name("host.sh")],
        input=data.encode(),
        capture_output=True,
        check=False,
    )
    if proc.returncode:
        raise ValueError("Java runner failed. Check host.sh --test first.")
    results = proc.stdout.splitlines()
    if len(results) != len(rows):
        raise ValueError("Incomplete Java output")
    changed = []
    for row, line in zip(rows, results, strict=True):
        result = json.loads(line)
        if any(result[k] != row[k] for k in ("text", "rules", "version")):
            changed.append(row["utterance"])
    return {"total": len(rows), "mismatches": len(changed), "utterances": changed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dictionary", type=Path)
    args = parser.parse_args()
    try:
        terms = (
            json.loads(args.dictionary.read_text(encoding="utf-8"))
            if args.dictionary
            else {}
        )
        report = verify([json.loads(line) for line in sys.stdin], terms)
    except (KeyError, TypeError, OSError, ValueError):
        parser.error("Check the full review stream, dictionary and host.sh --test.")
    print(json.dumps(report))
    return int(report["mismatches"] > 0)


if __name__ == "__main__":
    sys.exit(main())
