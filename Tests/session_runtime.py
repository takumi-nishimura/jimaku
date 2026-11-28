"""Exercise the public cursor and the model-independent diarization interval logic."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.session_watch import watch  # noqa: E402
from runtime.speakers import turns_for_span  # noqa: E402


class SessionRuntimeTests(unittest.TestCase):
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
    unittest.main()
