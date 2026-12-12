"""Read complete events from a local saved session."""

import argparse
import json
import time
from pathlib import Path


def watch(directory: Path, cursor: int, wait: float, limit: int) -> dict:
    directory = directory.resolve(strict=True)
    for path in (directory, *directory.parents):
        if not path.name:
            continue
        if path.name == "jimaku-providers":
            raise ValueError("This recording is reserved for local minutes")
        for marker in (
            path / ".confidential",
            path.with_name(f".{path.name}.confidential"),
        ):
            try:
                marker.lstat()
            except FileNotFoundError:
                continue
            raise ValueError("This recording is reserved for local minutes")
    metadata = json.loads((directory / "session.json").read_bytes())
    schema = metadata["schema"]
    if type(schema) is not int or not (
        (schema == 1 and "provider" not in metadata)
        or (schema == 2 and metadata.get("provider") == "jimaku")
    ):
        raise ValueError("Unsupported session schema")
    deadline = time.monotonic() + wait
    terminal = directory / "end.json"
    events = []
    with (directory / "events.jsonl").open("rb") as journal:
        if cursor > journal.seek(0, 2):
            raise ValueError("Cursor extends beyond the journal")
        if cursor:
            journal.seek(cursor - 1)
            if journal.read(1) != b"\n":
                raise ValueError("Cursor is not on a journal boundary")
        journal.seek(cursor)
        while True:
            # A committed end marker guarantees no additional bytes will arrive.
            closed = terminal.is_file()
            raw = journal.readline(1 << 20)
            if raw.endswith(b"\n"):
                if len(events) == limit:
                    return {
                        "session": metadata,
                        "events": events,
                        "cursor": cursor,
                        "has_more": True,
                        "closed": closed,
                    }
                events.append(json.loads(raw))
                cursor = journal.tell()
                continue
            if len(raw) == 1 << 20 or (closed and raw):
                raise ValueError("Incomplete or oversized journal event")
            if events or closed or time.monotonic() >= deadline:
                return {
                    "session": metadata,
                    "events": events,
                    "cursor": cursor,
                    "has_more": False,
                    "closed": closed,
                }
            journal.seek(cursor)
            time.sleep(min(0.2, max(0.0, deadline - time.monotonic())))


def main() -> None:
    parser = argparse.ArgumentParser(prog="jimaku watch")
    parser.add_argument("directory", type=Path)
    parser.add_argument("--cursor", type=int, default=0)
    parser.add_argument("--wait", type=float, default=0)
    parser.add_argument("--limit", type=int, default=200)
    options = parser.parse_args()
    if (
        options.cursor < 0
        or not 0 <= options.wait <= 30
        or not 1 <= options.limit <= 1000
    ):
        parser.error(
            "Use a nonnegative cursor, wait of up to 30 seconds, and limit of 1–1000."
        )
    try:
        print(
            json.dumps(
                watch(options.directory, options.cursor, options.wait, options.limit),
                ensure_ascii=False,
            )
        )
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(2, f"jimaku: {error}\n")


if __name__ == "__main__":
    main()
