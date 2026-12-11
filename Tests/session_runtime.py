"""Exercise the public cursor and the model-independent diarization interval logic."""

import array
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import wave
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.session_watch import watch  # noqa: E402
from runtime.speakers import turns_for_span  # noqa: E402


class SessionRuntimeTests(unittest.TestCase):
    def test_whole_file_rejects_incompatible_options_before_starting(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            env = {**os.environ, "JIMAKU_STATE": str(root / "state")}

            def run(*args):
                return subprocess.run(
                    [str(APP_BINARY), *args],
                    env=env,
                    check=False,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            live = run("--headless", "--whole-file")
            self.assertNotEqual(live.returncode, 0)
            self.assertIn("reprocess 専用", live.stderr)

            metadata = {
                "schema": 1,
                "id": "original",
                "input": "microphone",
                "language": "ja",
                "target": "en",
                "startedAt": "2026-01-01T00:00:00Z",
                "recording": True,
                "speakers": True,
            }
            (root / "session.json").write_text(json.dumps(metadata))
            (root / "audio.caf").touch()
            (root / "end.json").write_text("{}")
            prefix = ("reprocess", str(root), "--whole-file")
            cohere = (*prefix, "--engine", "cohere")
            compatible = (*cohere, "--no-speakers", "--to", "off")
            incompatible_options = (
                "--drafts",
                "--translate-final-only",
                "--no-vad",
                "--record",
                "--mic",
                "--save",
                "--check-audio",
            )
            cases = [
                (prefix, "--engine cohere"),
                (cohere, "--to off"),
                *(((*compatible, option), option) for option in incompatible_options),
                ((*compatible, "--draft-model", "nano"), "--draft-model"),
                ((*compatible, "--file", "other.caf"), "--file"),
            ]
            for arguments, detail in cases:
                with self.subTest(arguments=arguments):
                    result = run(*arguments)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(detail, result.stderr)
                    self.assertIn("--whole-file", result.stderr)
                    self.assertFalse((root / "reprocessed").exists())

            speakers = run(*cohere, "--speakers", "--to", "off")
            self.assertNotEqual(speakers.returncode, 0)
            self.assertIn("--whole-file に必要な Silero VAD", speakers.stderr)
            self.assertNotIn("--no-speakers", speakers.stderr)
            self.assertTrue((root / "reprocessed").exists())

    def test_engine_selection_and_draft_model_validation(self):
        with tempfile.TemporaryDirectory() as scratch:
            env = {**os.environ, "JIMAKU_STATE": scratch}

            def run(*args):
                return subprocess.run(
                    [str(APP_BINARY), "--headless", "--to", "off", *args],
                    env=env,
                    check=False,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            self.assertIn("The whisper.cpp worker is missing", run().stderr)
            self.assertIn(
                "The whisper.cpp worker is missing",
                run("--engine", "whispercpp", "--draft-model", "base").stderr,
            )
            self.assertIn("Cohere の音声認識", run("--engine", "cohere").stderr)
            self.assertIn(
                "Cohere の音声認識",
                run("--engine", "cohere", "--draft-model", "nano", "--drafts").stderr,
            )
            for args in (
                ("--engine", "cohere", "--draft-model", "base"),
                ("--draft-model", "base", "--engine", "cohere"),
            ):
                with self.subTest(args=args):
                    result = run(*args)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("Cohere の --draft-model には nano", result.stderr)
            for mode in ("clean", "verbatim"):
                with self.subTest(mode=mode):
                    result = run("--cohere-transcript-mode", mode)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("--engine cohere", result.stderr)
            invalid = run("--engine", "cohere", "--cohere-transcript-mode", "invalid")
            self.assertEqual(invalid.returncode, 1)
            self.assertIn("verbatim", invalid.stderr)
            self.assertIn("clean", invalid.stderr)

    def test_cohere_workers_share_language_and_use_selected_transcript_mode(self):
        repo = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as scratch:
            state = Path(scratch)
            contents = state / "jimaku.app/Contents"
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            binary = contents / "MacOS/jimaku"
            binary.parent.mkdir()
            shutil.copy2(APP_BINARY, binary)
            shutil.copyfile(repo / "runtime/Info.plist", contents / "Info.plist")
            python = state / "python/bin/python"
            python.parent.mkdir(parents=True)
            python.symlink_to(sys.executable)
            for name in ("cohere", "cohere-nano"):
                model = state / "models" / name
                model.mkdir(parents=True)
                for asset in ("config.json", "model.safetensors"):
                    (model / asset).touch()

            trace = state / "requests.jsonl"
            (resources / "cohere_asr_worker.py").write_text(
                """\
import argparse
import json
import os
import sys
from pathlib import Path
from types import SimpleNamespace
from runtime.cohere_asr_worker import serve

parser = argparse.ArgumentParser()
parser.add_argument("--model", type=Path)
parser.add_argument("--language")
parser.add_argument("--transcript-mode", choices=("verbatim", "clean"), default="verbatim")
args = parser.parse_args()
name = args.model.name

def generate(pcm, *, language, word_timestamps):
    with open(os.environ["TEST_COHERE_TRACE"], "a") as trace:
        print(json.dumps([name, language, args.transcript_mode]), file=trace)
    text = (
        "暫定字幕です。" if name == "cohere-nano" else "暫定字幕です。確定字幕です"
    )
    return SimpleNamespace(text=text, segments=[])

serve(sys.stdin.buffer, sys.stdout, generate, args.language)
"""
            )
            audio = state / "speech.wav"
            with wave.open(str(audio), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                samples = array.array(
                    "h", [0] * 3200 + [4000, -4000] * 12000 + [0] * 9600
                )
                stream.writeframes(samples.tobytes())

            def run(*args):
                return subprocess.run(
                    [str(binary), *args],
                    env={
                        **os.environ,
                        "JIMAKU_STATE": scratch,
                        "PYTHONPATH": str(repo),
                        "TEST_COHERE_TRACE": str(trace),
                    },
                    check=False,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            def run_live(drafts, *args):
                return run(
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--draft-model",
                    "nano",
                    "--headless",
                    drafts,
                    "--json",
                    "--to",
                    "off",
                    *args,
                )

            def take_trace():
                calls = [json.loads(line) for line in trace.read_text().splitlines()]
                trace.unlink()
                return calls

            dual = run_live("--drafts")
            self.assertEqual(dual.returncode, 0, dual.stderr)
            captions = [json.loads(line) for line in dual.stdout.splitlines()]
            self.assertEqual(
                [
                    (item["stage"], item["source"], item["sourceLanguage"])
                    for item in captions
                ],
                [
                    ("draft", "暫定字幕です。", "ja"),
                    ("draft", "暫定字幕です。", "ja"),
                    ("final", "暫定字幕です。確定字幕です", "ja"),
                ],
            )
            self.assertNotIn("committedSource", captions[0])
            self.assertEqual(captions[1]["committedSource"], "暫定字幕です。")
            self.assertEqual(captions[2]["committedSource"], "暫定字幕です。")
            self.assertFalse(any("committedTranslation" in item for item in captions))
            self.assertEqual(
                take_trace(),
                [
                    ["cohere-nano", "auto", "verbatim"],
                    ["cohere-nano", "ja", "verbatim"],
                    ["cohere", "ja", "verbatim"],
                ],
            )

            session = state / "recording"
            clean_mode = ("--cohere-transcript-mode", "clean")
            clean = run_live(
                "--drafts", *clean_mode, "--save", str(session), "--record"
            )
            self.assertEqual(clean.returncode, 0, clean.stderr)
            self.assertEqual(
                take_trace(),
                [
                    ["cohere-nano", "auto", "clean"],
                    ["cohere-nano", "ja", "clean"],
                    ["cohere", "ja", "clean"],
                ],
            )
            events = [
                json.loads(line)
                for line in (session / "events.jsonl").read_text().splitlines()
            ]
            utterances = [event for event in events if event["kind"] == "utterance"]
            self.assertEqual(len(utterances), 1)
            self.assertEqual(utterances[0]["committedSource"], "暫定字幕です。")
            self.assertNotIn("committedTranslation", utterances[0])

            segmenter = state / "jimaku-whisper-worker"
            segmenter.write_text("#!/bin/sh\nprintf '3200,19200\\n'\n")
            segmenter.chmod(0o755)
            (state / "models/ggml-silero-v6.2.0.bin").touch()
            for mode, options in (("verbatim", ()), ("clean", clean_mode)):
                for segmentation in ((), ("--whole-file",)):
                    with self.subTest(mode=mode, segmentation=segmentation):
                        result = run("reprocess", str(session), *segmentation, *options)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(take_trace(), [["cohere", "auto", mode]])

            (state / "models/cohere-nano/config.json").unlink()
            missing = run_live("--drafts")
            self.assertNotEqual(missing.returncode, 0)
            self.assertIn("./jimaku setup --with-cohere", missing.stderr)
            self.assertFalse(trace.exists())
            final_only = run_live("--no-drafts")
            self.assertEqual(final_only.returncode, 0, final_only.stderr)
            self.assertEqual(
                take_trace(),
                [["cohere", "auto", "verbatim"]],
            )

    def test_whole_file_reprocess_writes_aligned_speaker_windows(self):
        repo = Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            state = root / "state"
            contents = state / "jimaku.app/Contents"
            resources = contents / "Resources"
            resources.mkdir(parents=True)
            binary = contents / "MacOS/jimaku"
            binary.parent.mkdir()
            shutil.copy2(APP_BINARY, binary)
            shutil.copyfile(repo / "runtime/Info.plist", contents / "Info.plist")
            for environment in ("python", "speaker-python"):
                python = state / environment / "bin/python"
                python.parent.mkdir(parents=True)
                python.symlink_to(sys.executable)
            for model in ("cohere", "diarization"):
                directory = state / "models" / model
                directory.mkdir(parents=True)
                (directory / "config.json").touch()
                (directory / "model.safetensors").touch()

            (resources / "cohere_asr_worker.py").write_text(
                """import argparse
import sys
from pathlib import Path
from types import SimpleNamespace
from runtime.cohere_asr_worker import serve

parser = argparse.ArgumentParser()
parser.add_argument("--model", type=Path)
parser.add_argument("--language")
parser.add_argument("--transcript-mode", choices=("verbatim", "clean"), default="verbatim")
args = parser.parse_args()

def generate(pcm, *, language, word_timestamps):
    return SimpleNamespace(text="確定字幕です", segments=[])

serve(sys.stdin.buffer, sys.stdout, generate, args.language)
"""
            )
            (resources / "speakers.py").write_text(
                """import json
import os
import struct
import sys
import time

print(json.dumps({"ready": True}), flush=True)
received = 0

def read_exact(size):
    data = bytearray()
    while len(data) < size:
        chunk = sys.stdin.buffer.read(size - len(data))
        if not chunk:
            raise EOFError("truncated speaker request")
        data.extend(chunk)
    return bytes(data)

while True:
    header = sys.stdin.buffer.read(4)
    if not header:
        break
    if len(header) != 4:
        raise EOFError("truncated speaker header")
    (size,) = struct.unpack("<I", header)
    read_exact(size)
    start = received / 16000
    received += size // 4
    end = received / 16000
    if size:
        time.sleep(0.1)
    turns = []
    if end - start > 0.6:
        turns = [
            {
                "start": round(start + 0.25, 6),
                "end": round(end - 0.25, 6),
                "speaker": int(start // 5) % 2 + 1,
            }
        ]
    with open(os.environ["TEST_SPEAKER_TRACE"], "a") as trace:
        print(size, file=trace)
    print(json.dumps({"start": start, "end": end, "turns": turns}), flush=True)
    if size == 0:
        break
"""
            )
            segmenter = state / "jimaku-whisper-worker"
            segmenter.write_text("#!/bin/sh\nprintf '16000,32000\\n'\n")
            segmenter.chmod(0o755)
            (state / "models/ggml-silero-v6.2.0.bin").touch()

            sample_count = int(20.8 * 16000)
            wav = root / "input.wav"
            with wave.open(str(wav), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                stream.writeframes(array.array("h", [0] * sample_count).tobytes())
            original = root / "original"
            original.mkdir()
            subprocess.run(
                ["afconvert", "-f", "caff", "-d", "LEI16@16000", str(wav), str(original / "audio.caf")],
                check=True,
                capture_output=True,
                text=True,
            )
            metadata = {
                "schema": 1,
                "id": "original",
                "input": "microphone",
                "language": "ja",
                "target": "off",
                "engine": "cohere",
                "startedAt": "2026-01-01T00:00:00Z",
                "recording": True,
                "speakers": False,
            }
            (original / "session.json").write_text(json.dumps(metadata))
            (original / "end.json").write_text("{}")
            speaker_trace = root / "speaker-requests.txt"

            def run(*args):
                return subprocess.run(
                    [str(binary), *args],
                    env={
                        **os.environ,
                        "JIMAKU_STATE": str(state),
                        "PYTHONPATH": str(repo),
                        "TEST_SPEAKER_TRACE": str(speaker_trace),
                    },
                    check=False,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            def output_directory(result):
                prefix = "jimaku: Session: "
                paths = [
                    line.removeprefix(prefix)
                    for line in result.stderr.splitlines()
                    if line.startswith(prefix)
                ]
                self.assertEqual(len(paths), 1, result.stderr)
                return Path(paths[0])

            def events_in(directory):
                journal = directory / "events.jsonl"
                return [json.loads(line) for line in journal.read_text().splitlines()]

            result = run(
                "reprocess", str(original), "--engine", "cohere", "--whole-file",
                "--speakers", "--to", "off",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            events = events_in(output_directory(result))
            speaker_events = [event for event in events if event["kind"] == "speaker_window"]
            self.assertEqual(len(speaker_events), 5)
            expected_spans = [
                (0.0, 5.0),
                (5.0, 10.0),
                (10.0, 15.0),
                (15.0, 20.0),
                (20.0, 20.8),
            ]
            for event, (start, end) in zip(speaker_events, expected_spans):
                self.assertEqual(event["status"], "ready")
                self.assertAlmostEqual(event["start"], start, places=6)
                self.assertAlmostEqual(event["end"], end, places=6)
            self.assertNotIn(
                "backlog_skipped", [event["status"] for event in speaker_events]
            )
            self.assertEqual(
                [event["turns"][0]["speaker"] for event in speaker_events],
                [1, 2, 1, 2, 1],
            )
            self.assertEqual(
                [int(size) for size in speaker_trace.read_text().splitlines()],
                [320000, 320000, 320000, 320000, 51200, 0],
            )
            utterances = [event for event in events if event["kind"] == "utterance"]
            self.assertEqual(len(utterances), 1)
            self.assertAlmostEqual(utterances[0]["start"], 0.85, places=6)
            self.assertAlmostEqual(utterances[0]["end"], 2.15, places=6)
            end_events = [event for event in events if event["kind"] == "end"]
            self.assertEqual(len(end_events), 1)
            self.assertEqual(end_events[0]["status"], "complete")
            self.assertAlmostEqual(end_events[0]["end"], 20.8, places=6)

            speaker_trace.unlink()
            without_speakers = run(
                "reprocess", str(original), "--engine", "cohere", "--whole-file",
                "--no-speakers", "--to", "off",
            )
            self.assertEqual(without_speakers.returncode, 0, without_speakers.stderr)
            events = events_in(output_directory(without_speakers))
            self.assertFalse(
                [event for event in events if event["kind"] == "speaker_window"]
            )
            self.assertFalse(speaker_trace.exists())

    def test_reprocess_inherits_the_saved_engine_unless_overridden(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            env = {**os.environ, "JIMAKU_STATE": str(root / "state")}

            def write_session(name, engine):
                directory = root / name
                directory.mkdir()
                metadata = {
                    "schema": 1,
                    "id": name,
                    "input": "system",
                    "language": "auto",
                    "target": "off",
                    "startedAt": "2026-01-01T00:00:00Z",
                    "recording": True,
                    "speakers": False,
                    "reprocessOf": None,
                }
                if engine is not None:
                    metadata["engine"] = engine
                (directory / "session.json").write_text(json.dumps(metadata))
                (directory / "audio.caf").write_bytes(b"")
                (directory / "end.json").write_text("{}")
                return directory

            def reprocess(directory, *args):
                return subprocess.run(
                    [str(APP_BINARY), "reprocess", str(directory), *args],
                    env=env,
                    check=False,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )

            cohere = write_session("cohere session", "cohere")
            self.assertIn("Cohere の音声認識", reprocess(cohere).stderr)
            self.assertIn(
                "ライブ認識",
                reprocess(cohere, "--draft-model", "nano", "--drafts").stderr,
            )
            self.assertIn(
                "The whisper.cpp worker is missing",
                reprocess(cohere, "--engine", "whispercpp").stderr,
            )
            legacy = write_session("legacy session", None)
            self.assertIn("The whisper.cpp worker is missing", reprocess(legacy).stderr)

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
                    self.assertEqual(metadata["engine"], "whispercpp")
                    self.assertEqual((directory / "audio.caf").is_file(), recording)

            self.assertEqual(len(list(sessions.iterdir())), 2)
            overridden = run("--save", sessions_dir=override)
            self.assertEqual(saved_directory(overridden).parent, override.resolve())
            self.assertEqual(len(list(override.iterdir())), 1)
            self.assertFalse((state / "sessions").exists())

            cohere = run("--save", "--engine", "cohere", sessions_dir=override)
            cohere_metadata = json.loads(
                (saved_directory(cohere) / "session.json").read_text()
            )
            self.assertEqual(cohere_metadata["engine"], "cohere")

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
