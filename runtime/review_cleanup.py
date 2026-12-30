"""Replay Japanese utterances through the current checkout without changing the session."""

import argparse
import json
import subprocess
from pathlib import Path

from session_export import _records
from session_watch import ordinary_session, reprocessed_session


def main():
    parser = argparse.ArgumentParser(prog="jimaku dev review-cleanup")
    parser.add_argument("directory", type=Path)
    parser.add_argument("--reprocessed", action="store_true")
    parser.add_argument("--dictionary", type=Path)
    parser.add_argument("--changes-only", action="store_true")
    args = parser.parse_args()
    directory = args.directory
    try:
        if args.reprocessed:
            directory = reprocessed_session(directory)
        directory, metadata = ordinary_session(directory)
        # Validate the entire journal before emitting any text.
        rows = [
            json.dumps(event, ensure_ascii=False)
            for event in _records(directory, metadata["schema"])
            if event["kind"] == "utterance"
            and event.get("language", metadata.get("language")) == "ja"
        ]
    except (ValueError, OSError, KeyError, TypeError):
        parser.error("Expected a closed, readable, ordinary Jimaku session.")
    command = [
        "swift",
        "run",
        "--disable-sandbox",
        "--package-path",
        str(Path(__file__).resolve().parents[1]),
        "jimaku",
        "review-cleanup",
    ]
    if args.dictionary:
        command.extend(["--dictionary", str(args.dictionary.resolve())])
    if args.changes_only:
        command.append("--changes-only")
    result = subprocess.run(command, check=False, input="\n".join(rows).encode())
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
