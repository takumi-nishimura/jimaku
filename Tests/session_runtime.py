"""Exercise the public cursor and the model-independent diarization interval logic."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.session_watch import watch  # noqa: E402
from runtime.speakers import turns_for_span  # noqa: E402


class SessionRuntimeTests(unittest.TestCase):
    def test_save_uses_a_timestamped_directory_when_path_is_omitted(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            state = root / "jimaku state"
            sessions = state / "sessions"

            def run(*args):
                return subprocess.run(
                    [str(APP_BINARY), "--headless", "--to", "off", *args],
                    cwd=root,
                    env={**os.environ, "JIMAKU_STATE": str(state)},
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            invalid = run("--save", "--check-audio")
            self.assertIn("cannot be used with --check-audio", invalid.stderr)
            self.assertFalse(sessions.exists())

            for recording, args in (
                (False, ("--save",)),
                (True, ("--save", "--record")),
            ):
                with self.subTest(recording=recording):
                    result = run(*args)
                    # Missing model assets stop input startup after the session has opened.
                    self.assertIn("Run ./jimaku setup", result.stderr)
                    line = next(
                        line
                        for line in result.stderr.splitlines()
                        if line.startswith("jimaku: Session: ")
                    )
                    directory = Path(line.removeprefix("jimaku: Session: "))
                    self.assertEqual(directory.parent.resolve(), sessions.resolve())
                    metadata = json.loads((directory / "session.json").read_text())
                    started = datetime.fromisoformat(
                        metadata["startedAt"].replace("Z", "+00:00")
                    )
                    stamp = started.astimezone().strftime("%Y-%m-%d_%H-%M-%S")
                    self.assertRegex(directory.name, rf"^{stamp}(?:-\d+)?$")
                    self.assertEqual(metadata["recording"], recording)
                    self.assertEqual((directory / "audio.caf").is_file(), recording)

            self.assertEqual(len(list(sessions.iterdir())), 2)
            explicit = run("--save", "named session")
            self.assertIn(
                f"Session: {root.resolve() / 'named session'}", explicit.stderr
            )
            metadata = root / "named session" / "session.json"
            existing = metadata.read_bytes()
            duplicate = run("--save", "named session")
            self.assertNotIn("Session: ", duplicate.stderr)
            self.assertEqual(metadata.read_bytes(), existing)

    def test_cursor_advances_only_over_complete_records_and_replays_once(self):
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            (directory / "session.json").write_text('{"schema":1,"id":"test"}')
            journal = directory / "events.jsonl"
            first = {"seq": 1, "kind": "utterance", "source": "実験"}
            second = {"seq": 2, "kind": "end"}
            first_line = json.dumps(first, ensure_ascii=False).encode() + b"\n"
            journal.write_bytes(first_line + b'{"seq":2')
            page = watch(directory, 0, 0, 1)
            self.assertEqual(page["events"], [first])
            self.assertEqual(page["cursor"], len(first_line))
            self.assertEqual(watch(directory, page["cursor"], 0, 1)["events"], [])
            with journal.open("ab") as stream:
                stream.write(b',"kind":"end"}\n')
            (directory / "end.json").touch()
            self.assertTrue(watch(directory, 0, 0, 1)["has_more"])
            tail = watch(directory, page["cursor"], 0, 1)
            self.assertEqual(tail["events"], [second])
            self.assertTrue(tail["closed"])
            self.assertEqual(watch(directory, tail["cursor"], 0, 1)["events"], [])
            with self.assertRaises(ValueError):
                watch(directory, page["cursor"] - 1, 0, 1)

    def test_overlap_is_unknown_and_lookahead_uses_the_absolute_timeline(self):
        self.assertEqual(
            turns_for_span([(29.5, 30.5, 0), (30.0, 31.0, 1)], 29.8, 30.8),
            [
                {"start": 29.8, "end": 30.0, "speaker": 1},
                {"start": 30.0, "end": 30.5, "speaker": None},
                {"start": 30.5, "end": 30.8, "speaker": 2},
            ],
        )


if __name__ == "__main__":
    APP_BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main()
