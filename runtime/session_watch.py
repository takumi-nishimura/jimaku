"""Read complete events from a local saved session."""

import argparse
import json
import os
import stat
import time
from pathlib import Path
from typing import BinaryIO


def open_session_file(path: Path) -> BinaryIO:
    """Do not follow an individual file into a reserved session or wait on a FIFO."""
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("Expected a regular private session file")
        return os.fdopen(descriptor, "rb")
    except BaseException:
        os.close(descriptor)
        raise


def read_session_object(path: Path) -> dict:
    with open_session_file(path) as handle:
        data = handle.read((1 << 20) + 1)
    if len(data) > 1 << 20:
        raise ValueError("Oversized session metadata")
    value = json.loads(data)
    if not isinstance(value, dict):
        raise ValueError("Invalid session metadata")
    return value


def ordinary_session(directory: Path) -> tuple[Path, dict]:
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
    metadata = read_session_object(directory / "session.json")
    if metadata.get("privacy") == "confidential":
        raise ValueError("This recording is reserved for local minutes")
    schema = metadata["schema"]
    if type(schema) is not int or not (
        (schema == 1 and "provider" not in metadata)
        or (schema == 2 and metadata.get("provider") == "jimaku")
    ):
        raise ValueError("Unsupported session schema")
    return directory, metadata


def reprocessed_session(directory: Path) -> Path:
    """Resolve one complete child without guessing which run owns a cursor."""
    parent, metadata = ordinary_session(directory)
    identity = metadata.get("id")
    if not isinstance(identity, str) or not identity or not metadata.get("recording"):
        raise ValueError("--reprocessed requires the original recording directory")
    runs = parent / "reprocessed"
    if runs.is_symlink():
        raise ValueError("Unexpected link in reprocessed directory")
    try:
        children = [p for p in runs.iterdir() if p.is_symlink() or p.is_dir()]
    except FileNotFoundError:
        children = []
    if not children:
        raise ValueError("No reprocessing result yet. Check the recording status.")
    if len(children) != 1:
        raise ValueError(
            "Multiple runs. Specify reprocessed/<id> without --reprocessed."
        )
    child = children[0]
    if child.is_symlink():
        raise ValueError("Unexpected link to a reprocessing result")
    try:
        result, info = ordinary_session(child)
        if info.get("reprocessOf") != identity:
            raise ValueError("Reprocessing result belongs to another recording")
        if read_session_object(result / "end.json").get("status") == "complete":
            return result
    except FileNotFoundError:
        pass
    raise ValueError("Reprocessing is incomplete. Inspect reprocessed/<id> directly.")


def watch(directory: Path, cursor: int, wait: float, limit: int) -> dict:
    directory, metadata = ordinary_session(directory)
    deadline = time.monotonic() + wait
    terminal = directory / "end.json"
    events = []
    with open_session_file(directory / "events.jsonl") as journal:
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
    parser = argparse.ArgumentParser(prog="jimaku session watch")
    parser.add_argument("directory", type=Path)
    parser.add_argument(
        "--reprocessed",
        action="store_true",
        help="Read the sole completed replay of this recording.",
    )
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
        directory = (
            reprocessed_session(options.directory)
            if options.reprocessed
            else options.directory
        )
        print(
            json.dumps(
                watch(directory, options.cursor, options.wait, options.limit),
                ensure_ascii=False,
            )
        )
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(2, f"jimaku: {error}\n")


if __name__ == "__main__":
    main()
