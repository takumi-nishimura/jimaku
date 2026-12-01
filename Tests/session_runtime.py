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
    def test_confirm_start_requires_an_interactive_microphone(self):
        with tempfile.TemporaryDirectory() as scratch:
            session = Path(scratch) / "session"
            for options in ([], ["--mic", "--headless"], ["--mic", "--check-audio"]):
                with self.subTest(options=options):
                    result = subprocess.run(
                        [str(APP_BINARY), *options, "--confirm-start", "--save", str(session)],
                        capture_output=True, text=True, timeout=10,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("--confirm-start", result.stderr)
                    self.assertFalse(session.exists())

    def test_save_uses_a_timestamped_directory_when_path_is_omitted(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            state = root / "jimaku state"
            home = root / "home"
            sessions = home / "Jimaku" / "sessions"
            override = root / "separate sessions"
            home.mkdir()
            env = {**os.environ, "HOME": str(home), "JIMAKU_STATE": str(state)}
            env.pop("JIMAKU_SESSIONS_DIR", None)

            def run(*args, sessions_dir=None):
                run_env = dict(env)
                if sessions_dir is not None:
                    run_env["JIMAKU_SESSIONS_DIR"] = str(sessions_dir)
                return subprocess.run(
                    [str(APP_BINARY), "--headless", "--to", "off", *args],
                    cwd=root,
                    env=run_env,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            def saved_directory(result):
                prefix = "jimaku: Session: "
                for line in result.stderr.splitlines():
                    if line.startswith(prefix):
                        return Path(line.removeprefix(prefix)).resolve()
                self.fail(f"Missing session path in output:\n{result.stderr}")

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
                    directory = saved_directory(result)
                    self.assertEqual(directory.parent, sessions.resolve())
                    metadata = json.loads((directory / "session.json").read_text())
                    started = datetime.fromisoformat(
                        metadata["startedAt"].replace("Z", "+00:00")
                    )
                    stamp = started.astimezone().strftime("%Y-%m-%d_%H-%M-%S")
                    self.assertRegex(directory.name, rf"^{stamp}(?:-\d+)?$")
                    self.assertEqual(metadata["recording"], recording)
                    self.assertEqual((directory / "audio.caf").is_file(), recording)

            self.assertEqual(len(list(sessions.iterdir())), 2)
            overridden = run("--save", sessions_dir=override)
            self.assertEqual(saved_directory(overridden).parent, override.resolve())
            self.assertEqual(len(list(override.iterdir())), 1)
            self.assertFalse((state / "sessions").exists())

            explicit = run("--save", "named session", sessions_dir=override)
            self.assertEqual(
                saved_directory(explicit), root.resolve() / "named session"
            )
            metadata = root / "named session" / "session.json"
            existing = metadata.read_bytes()
            duplicate = run("--save", "named session", sessions_dir=override)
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
