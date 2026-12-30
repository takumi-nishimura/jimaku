"""Exercise the public cursor and the model-independent diarization interval logic."""

import array
import json
import os
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
import wave
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.session_export import export_session  # noqa: E402
from runtime.session_watch import watch  # noqa: E402
from runtime.speakers import turns_for_span  # noqa: E402


class SessionRuntimeTests(unittest.TestCase):
    def make_app_bundle(self, root):
        repo = Path(__file__).resolve().parents[1]
        state = root / "state"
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
        return repo, state, binary, resources

    def write_cohere_model(self, state):
        model = state / "models/cohere"
        model.mkdir(parents=True)
        for asset in ("config.json", "model.safetensors"):
            (model / asset).touch()

    def write_translation_model(self, state):
        model = state / "models/plamo"
        model.mkdir(parents=True)
        (model / "config.json").touch()

    def write_test_audio(self, path):
        with wave.open(str(path), "wb") as stream:
            stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            samples = array.array("h", [0] * 3200 + [4000, -4000] * 8000 + [0] * 9600)
            stream.writeframes(samples.tobytes())

    def test_duplex_pcm_preserves_order_duration_and_resampler_tails(self):
        with tempfile.TemporaryDirectory() as scratch:
            local, peer = Path(scratch) / "local.wav", Path(scratch) / "peer.wav"

            def write(path, rate, samples):
                with wave.open(str(path), "wb") as out:
                    out.setparams((1, 2, rate, 0, "NONE", "not compressed"))
                    out.writeframes(array.array("h", samples).tobytes())

            def run(*extra):
                return subprocess.run(
                    [
                        APP_BINARY,
                        "duplex",
                        "--local-file",
                        local,
                        "--peer-file",
                        peer,
                        "--pcm",
                        *extra,
                    ],
                    capture_output=True,
                    timeout=10,
                )

            a = [-32768, 32767, 6060, 0] * 8000
            b = [12000, -4000] * 7000
            write(local, 16000, a)
            write(peer, 16000, b)
            result = run()
            self.assertEqual(result.returncode, 0, result.stderr)
            stereo = array.array("h", result.stdout)
            self.assertEqual(list(stereo[::2]), a)
            self.assertEqual(list(stereo[1::2]), b + [0] * (len(a) - len(b)))
            self.assertEqual(
                json.loads(result.stderr)["peer"]["tailFrames"], len(a) - len(b)
            )
            for rate in (22050, 44100, 48000):
                write(peer, rate, [9000] * (rate * 2))
                result = run()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(len(result.stdout), 4 * len(a))
                self.assertEqual(json.loads(result.stderr)["peer"]["tailFrames"], 0)
                self.assertGreater(array.array("h", result.stdout)[-1], 1000)
            self.assertEqual(len(run("--seconds", "1").stdout), 4 * 16000)
            peer.unlink()
            os.link(local, peer)
            same = run()
            self.assertNotEqual(same.returncode, 0)
            self.assertEqual(same.stdout, b"")

    def test_cleanup_replay_uses_raw_text_and_filters_unchanged_rows(self):
        with tempfile.TemporaryDirectory() as tmp:
            terms = Path(tmp) / "dictionary.json"
            terms.write_text('{"用後":"用語"}')
            row = {"utterance": 1, "start": 0, "end": 1, "source": "えっと、用後"}
            previous = {"text": "用語", "rules": ["dictionary"], "version": 1}
            result = subprocess.run(
                [APP_BINARY, "review-cleanup", "--dictionary", terms, "--changes-only"],
                input=json.dumps(row) + "\n" + json.dumps({**row, "cleanup": previous}),
                text=True,
                capture_output=True,
                timeout=5,
                check=True,
            )
            output = json.loads(result.stdout)
            self.assertEqual(output["text"], "用語")
            self.assertEqual(output["previous"], row["source"])
            self.assertEqual(output["rules"], ["filler", "dictionary"])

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
                "schema": 2,
                "id": "original",
                "provider": "jimaku",
                "input": "microphone",
                "language": "ja",
                "target": "en",
                "engine": "whispercpp",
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
            cpp = ("--engine", "speechcpp")
            ja = (*cpp, "--speech-model", "haas-ja-v1.5")
            self.assertIn("--speech-model", run(*cpp).stderr)
            self.assertIn("setup speech", run(*ja).stderr)
            for args, reason in (
                (("--speech-model", "haas-ja-v1.5"), "--engine speechcpp"),
                ((*cpp, "--speech-model", "../unknown"), "--speech-model"),
                ((*cpp, "--speech-model", "nemotron-3.5-transcribe"), "long-form"),
                (("--window", "24"), "--segmentation fixed"),
                (("--segmentation", "fixed"), "reprocess"),
                ((*ja, "--from", "en"), "日本語専用"),
                ((*ja, "--draft-model", "nano"), "--draft-model"),
                ((*ja, "--speech-device", "unknown"), "--speech-device"),
                ((*ja, "--low-power", "--speech-stream"), "--low-power"),
                (("--low-power", "--drafts"), "--low-power"),
                ((*ja, "--speech-keywords", "words"), "--speech-stream"),
                (
                    (*ja, "--speech-stream", "--speech-keywords", scratch),
                    "--speech-keywords",
                ),
                (
                    (*cpp, "--speech-model", "kanaria-v1.0", "--speech-stream"),
                    "--speech-stream",
                ),
                ((*ja, "--cohere-transcript-mode", "clean"), "--engine cohere"),
            ):
                with self.subTest(args=args):
                    result = run(*args)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(reason, result.stderr)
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

    def test_speech_replay_keeps_model_and_requests_timed_overlaps(self):
        with tempfile.TemporaryDirectory() as scratch:
            state = Path(scratch)
            runtime = state / "speech/0.20.1"
            runtime.mkdir(parents=True)
            (runtime / "haas-ja-v1.5.gguf").touch()
            helper = runtime / "jimaku-speech-worker"
            helper.write_text(
                "#!"
                + sys.executable
                + "\n"
                + r"""
import json, struct, sys
assert sys.argv[sys.argv.index("--device") + 1] == "cpu"
assert sys.argv[sys.argv.index("--language") + 1] == "ja"
print('{"type":"ready","vad_loaded":false}', flush=True)
incoming = sys.stdin.buffer
while header := incoming.read(24):
    magic, job, _, samples, _ = struct.unpack("<4sIIIQ", header)
    if not samples:
        break
    flags, _, first, last, prompt, _ = struct.unpack("<6I", incoming.read(24))
    incoming.read(prompt + samples * 4)
    assert flags & 2 and first < last
    assert (first == 0 and last < samples // 16) if job == 1 else first > 0
    print(json.dumps({"type": "segment", "job_id": job, "raw_text": "はい"}))
    print(json.dumps({"type": "chunk_done", "job_id": job, "language": "ja"}), flush=True)
"""
            )
            helper.chmod(0o755)
            directory = state / "source"
            directory.mkdir()
            metadata = {
                "schema": 2,
                "id": "original",
                "provider": "jimaku",
                "input": "file",
                "language": "auto",
                "target": "off",
                "engine": "speechcpp",
                "speechModel": "haas-ja-v1.5",
                "speechDevice": "cpu",
                "startedAt": "2026-01-01T00:00:00Z",
                "recording": True,
                "speakers": False,
            }
            (directory / "session.json").write_text(json.dumps(metadata))
            (directory / "end.json").write_text("{}")
            with wave.open(str(directory / "audio.caf"), "wb") as output:
                output.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                pcm = [4000, -4000] * 57600 + [0] * 3200 + [4000, -4000] * 18000
                output.writeframes(array.array("h", pcm).tobytes())
            result = subprocess.run(
                [str(APP_BINARY), "reprocess", str(directory), "--json"],
                env={**os.environ, "JIMAKU_STATE": scratch},
                timeout=20,
                text=True,
                capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            captions = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertEqual([c["source"] for c in captions], ["はい", "はい"])
            run = next((directory / "reprocessed").iterdir())
            saved = json.loads((run / "session.json").read_text())
            self.assertEqual(saved["speechModel"], "haas-ja-v1.5")
            self.assertEqual(saved["speechDevice"], "cpu")

    def test_fixed_windows_recover_empty_output_without_vad_or_terminal_leaks(self):
        with tempfile.TemporaryDirectory() as scratch:
            state = Path(scratch)
            runtime = state / "speech/0.20.1"
            runtime.mkdir(parents=True)
            weights = state / "full.gguf"
            weights.write_bytes(b"fixture")
            (runtime / "cohere-transcribe-2.0.gguf").symlink_to(weights)
            worker = runtime / "jimaku-speech-worker"
            worker.write_text(
                "#!"
                + sys.executable
                + "\n"
                + r"""
import json, struct, sys
print('{"type":"ready","vad_loaded":false}', flush=True)
data = sys.stdin.buffer
for index, expected in enumerate([27, 12, 12, 6]):
    magic, job, _, count, _ = struct.unpack("<4sIIIQ", data.read(24))
    flags, _, first, last, length, _ = struct.unpack("<6I", data.read(24))
    assert flags & 128 and not flags & 5 and count == expected * 16000
    assert (first,last) == [(0,24000),(0,0),(0,0),(3000,6000)][index]
    assert len(data.read(length+count*4)) == length+count*4
    if index in (1,3):
        print(json.dumps({"type":"segment","job_id":job,"raw_text":"PRIVATE_TEXT"}))
    print(json.dumps({"type":"chunk_done","job_id":job,"language":"en"}), flush=True)
"""
            )
            worker.chmod(0o755)
            source = state / "original"
            source.mkdir()
            metadata = {
                "schema": 2,
                "provider": "jimaku",
                "input": "file",
                "recording": True,
                "id": "source",
                "startedAt": "2026-01-01T00:00:00Z",
                "speakers": False,
                "engine": "whispercpp",
                "language": "auto",
                "target": "off",
            }
            (source / "session.json").write_text(json.dumps(metadata))
            (source / "end.json").write_text('{"status":"complete"}')
            with wave.open(str(source / "audio.caf"), "wb") as audio:
                audio.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                audio.writeframes(array.array("h", [45, -45] * (27 * 8000)).tobytes())
            command = [
                str(APP_BINARY),
                "reprocess",
                str(source),
                "--engine",
                "speechcpp",
                "--speech-model",
                "cohere-transcribe-2.0",
                "--segmentation",
                "fixed",
                "--machine-readable",
            ]
            env = {**os.environ, "JIMAKU_STATE": scratch}
            bad = subprocess.run(
                [*command, "--window", "25"],
                env=env,
                text=True,
                capture_output=True,
                timeout=15,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertFalse((source / "reprocessed").exists())
            result = subprocess.run(
                command, env=env, text=True, capture_output=True, timeout=15
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("PRIVATE_TEXT", result.stdout + result.stderr)
            self.assertNotIn(scratch, result.stdout + result.stderr)
            self.assertEqual(
                json.loads(result.stdout.splitlines()[-1])["coverageSeconds"], 27
            )
            run = next((source / "reprocessed").iterdir())
            events = watch(run, 0, 0, 100)["events"]
            self.assertEqual(
                [e["source"] for e in events if e["kind"] == "utterance"],
                ["PRIVATE_TEXT"] * 2,
            )
            self.assertEqual(
                [
                    (e["start"], e["end"])
                    for e in events
                    if e["kind"] == "recognition_review"
                ],
                [
                    (12.5, 24)
                ],  # Exclude the 0.5 s uncertainty margin of the preceding line.
            )
            self.assertFalse(any(e["kind"] == "input_unprocessed" for e in events))
            attempts = [
                json.loads(line)
                for line in (run / "recognition.jsonl").read_text().splitlines()
            ]
            self.assertTrue(attempts[0]["useRetries"])
            self.assertEqual(attempts[0]["primary"]["warning"], "empty")
            self.assertEqual(
                json.loads((source / "session.json").read_text()), metadata
            )

            # Exercise the bare command with a different engine in the parent.
            automatic = subprocess.run(
                command[:3], env=env, text=True, capture_output=True, timeout=15
            )
            self.assertEqual(automatic.returncode, 0, automatic.stderr)
            (selected,) = set((source / "reprocessed").iterdir()) - {run}
            info = json.loads((selected / "session.json").read_text())
            self.assertEqual(info["engine"], "speechcpp")
            self.assertEqual(info["speechModel"], "cohere-transcribe-2.0")
            self.assertEqual(info["segmentation"], "fixed")
            self.assertEqual(info["replayReason"], "full_coverage")
            self.assertEqual(automatic.stdout.splitlines(), ["PRIVATE_TEXT"] * 2)
            self.assertEqual(
                json.loads((source / "session.json").read_text()), metadata
            )

    def test_streamed_deltas_use_per_turn_language_and_private_dictionary(self):
        with tempfile.TemporaryDirectory() as scratch:
            state = Path(scratch)
            runtime = state / "speech/0.20.1"
            runtime.mkdir(parents=True)
            dictionary = state / "terms.txt"
            dictionary.write_text("private-term=テスト\n")
            worker = runtime / "jimaku-speech-worker"
            worker.write_text(
                "#!"
                + sys.executable
                + "\n"
                + r"""
import json, struct, sys
haas = sys.argv[sys.argv.index("--stream") + 1] == "haas"
print('{"type":"ready","vad_loaded":false}', flush=True)
data = sys.stdin.buffer
sent = 0
while header := data.read(24):
    magic, job, block, count, start = struct.unpack("<4sIIIQ", header)
    if magic == b"OPAS":
        break
    flags, _, _, _, length, offset = struct.unpack("<6I", data.read(24))
    assert magic == b"OPAL" and not flags & 2 and block > 0
    assert offset == sent
    assert data.read(length) == ("private-term=テスト\n".encode() if haas and not offset else b"")
    assert len(data.read(count * 4)) == count * 4
    if not haas:
        assert not flags & 0x30
    sent += count
    text = ("AI" if block == 1 else "Good") if flags & 1 else ("AIの会議" if block == 1 else "Good morning")
    if not flags & 1:
        sent = 0
    print(json.dumps({"type": "segment", "job_id": job, "raw_text": text}))
    print(json.dumps({"type": "chunk_done", "job_id": job, "language": "ja" if haas else ""}), flush=True)
"""
            )
            worker.chmod(0o755)
            audio = state / "speech.wav"
            with wave.open(str(audio), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                voice = [4000, -4000] * 3840
                stream.writeframes(
                    array.array("h", voice + [0] * 9600 + voice).tobytes()
                )
            for model, extra in (
                ("haas-ja-v1.5", ["--speech-keywords", str(dictionary)]),
                ("nemotron-3.5-asr-streaming-0.6b", []),
            ):
                (runtime / f"{model}.gguf").touch()
                saved = state / model
                result = subprocess.run(
                    [
                        str(APP_BINARY),
                        "--file",
                        str(audio),
                        "--to",
                        "off",
                        "--headless",
                        "--drafts",
                        "--json",
                        "--save",
                        str(saved),
                        "--engine",
                        "speechcpp",
                        "--speech-model",
                        model,
                        "--speech-stream",
                        *extra,
                    ],
                    env={**os.environ, "JIMAKU_STATE": scratch},
                    timeout=15,
                    text=True,
                    capture_output=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                captions = [json.loads(line) for line in result.stdout.splitlines()]
                finals = [item for item in captions if item["stage"] == "final"]
                self.assertEqual(len(finals), 2)
                self.assertTrue(
                    any(item.get("committedSource") == "AI" for item in captions)
                )
                if not extra:
                    self.assertEqual(
                        [item["sourceLanguage"] for item in finals], ["ja", "en"]
                    )
                metadata = (saved / "session.json").read_text()
                self.assertTrue(json.loads(metadata)["speechStreaming"])
                self.assertNotIn("terms.txt", metadata)
                self.assertNotIn(
                    "private-term", metadata + result.stdout + result.stderr
                )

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
            self.assertNotIn("cleanup", captions[0])
            self.assertNotIn("cleanup", captions[1])
            self.assertEqual(
                captions[2]["cleanup"]["text"], "暫定字幕です．確定字幕です"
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

            replay = (
                "--file",
                str(audio),
                "--engine",
                "cohere",
                "--from",
                "ja",
                "--to",
                "off",
            )
            for incompatible in (
                ("--machine-readable",),
                ("--json",),
                ("--save", str(state / "invalid")),
                ("--check-audio",),
                ("--drafts",),
                ("--draft-model", "nano"),
            ):
                invalid = run(*replay, "--benchmark", "offline", *incompatible)
                self.assertNotEqual(invalid.returncode, 0)
                if "--machine-readable" in incompatible:
                    status = json.loads(invalid.stdout)
                    self.assertEqual(status["reason"], "invalid_arguments")
                    self.assertNotIn(str(audio), invalid.stdout + invalid.stderr)
                else:
                    self.assertEqual(invalid.stdout, "")
                self.assertFalse(trace.exists())
            for mode in ("offline", "realtime"):
                result = run(*replay, "--benchmark", mode)
                self.assertEqual(result.returncode, 0, result.stderr)
                *updates, summary = [
                    json.loads(line) for line in result.stdout.splitlines()
                ]
                self.assertEqual(summary["mode"], mode)
                self.assertEqual(summary["inputSamples"], len(samples))
                self.assertEqual(summary["unprocessedSamples"], 0)
                self.assertEqual(summary["processCount"], 2)
                self.assertLessEqual(updates[-1]["at"], summary["seconds"])
                self.assertEqual(updates[-1]["caption"]["stage"], "final")
                if mode == "offline":
                    self.assertEqual(len(updates), 1)
                else:
                    self.assertEqual(updates[0]["caption"]["stage"], "draft")
                    self.assertGreaterEqual(summary["seconds"], len(samples) / 16000)
                take_trace()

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
    return SimpleNamespace(text="えっと、確定字幕です", segments=[])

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
                [
                    "afconvert",
                    "-f",
                    "caff",
                    "-d",
                    "LEI16@16000",
                    str(wav),
                    str(original / "audio.caf"),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            metadata = {
                "schema": 2,
                "id": "original",
                "provider": "jimaku",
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
                "reprocess",
                str(original),
                "--engine",
                "cohere",
                "--whole-file",
                "--speakers",
                "--to",
                "off",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            events = events_in(output_directory(result))
            speaker_events = [
                event for event in events if event["kind"] == "speaker_window"
            ]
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
            self.assertEqual(utterances[0]["source"], "えっと、確定字幕です")
            self.assertEqual(utterances[0]["cleanup"]["text"], "確定字幕です")
            self.assertAlmostEqual(utterances[0]["start"], 0.85, places=6)
            self.assertAlmostEqual(utterances[0]["end"], 2.15, places=6)
            end_events = [event for event in events if event["kind"] == "end"]
            self.assertEqual(len(end_events), 1)
            self.assertEqual(end_events[0]["status"], "complete")
            self.assertAlmostEqual(end_events[0]["end"], 20.8, places=6)

            speaker_trace.unlink()
            without_speakers = run(
                "reprocess",
                str(original),
                "--engine",
                "cohere",
                "--whole-file",
                "--no-speakers",
                "--to",
                "off",
            )
            self.assertEqual(without_speakers.returncode, 0, without_speakers.stderr)
            events = events_in(output_directory(without_speakers))
            self.assertFalse(
                [event for event in events if event["kind"] == "speaker_window"]
            )
            self.assertFalse(speaker_trace.exists())

            # Stop while the first utterance is in flight, before submitting the second.
            segmenter.write_text("#!/bin/sh\nprintf '16000,32000\\n96000,112000\\n'\n")
            worker = resources / "cohere_asr_worker.py"
            worker.write_text(
                worker.read_text().replace(
                    "    return SimpleNamespace",
                    "    import os, signal, time\n"
                    "    os.kill(os.getppid(), signal.SIGINT)\n"
                    "    time.sleep(0.2)\n"
                    "    return SimpleNamespace",
                )
            )
            stopped = run(
                "reprocess",
                str(original),
                "--engine",
                "cohere",
                "--whole-file",
                "--no-speakers",
                "--to",
                "off",
            )
            events = events_in(output_directory(stopped))
            self.assertEqual(events[-1]["status"], "stopped")
            self.assertEqual(sum(e["kind"] == "utterance" for e in events), 1)
            coverage = [e for e in events if e["kind"] == "asr_coverage"]
            self.assertAlmostEqual(coverage[-1]["end"], 2.15)
            skipped = [e for e in events if e["kind"] == "input_unprocessed"]
            self.assertAlmostEqual(skipped[-1]["start"], 2.15)
            self.assertAlmostEqual(skipped[-1]["end"], 20.8)

    def test_stop_before_asr_ready_closes_worker_and_marks_session_stopped(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_app_bundle(root)
            self.write_cohere_model(state)
            (resources / "cohere_asr_worker.py").write_text(
                """import os
import signal
import time
from pathlib import Path

os.kill(os.getppid(), signal.SIGINT)
time.sleep(2)
Path(os.environ["TEST_WAIT_EXPIRED"]).touch()
"""
            )
            audio = root / "input.wav"
            self.write_test_audio(audio)
            session = root / "session"
            expired = root / "expired"
            result = subprocess.run(
                [
                    str(binary),
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "off",
                    "--machine-readable",
                    "--save",
                    str(session),
                ],
                env={
                    **os.environ,
                    "JIMAKU_STATE": str(state),
                    "PYTHONPATH": str(repo),
                    "TEST_WAIT_EXPIRED": str(expired),
                },
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertFalse(expired.exists(), "worker was left waiting for readiness")
            self.assertEqual(result.stderr, "")
            terminal = json.loads(result.stdout.splitlines()[-1])
            self.assertEqual(terminal["status"], "stopped")
            self.assertEqual(terminal["reason"], "user_stop")

    def test_reprocess_inherits_the_saved_engine_unless_overridden(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            env = {**os.environ, "JIMAKU_STATE": str(root / "state")}

            def write_session(name, engine):
                directory = root / name
                directory.mkdir()
                metadata = {
                    "schema": 2,
                    "id": name,
                    "provider": "jimaku",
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
            legacy = write_session("legacy session", "whispercpp")
            legacy_metadata = json.loads((legacy / "session.json").read_text())
            legacy_metadata["schema"] = 1
            (legacy / "session.json").write_text(json.dumps(legacy_metadata))
            rejected = reprocess(legacy)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn("Unsupported session schema", rejected.stderr)

            del legacy_metadata["provider"], legacy_metadata["engine"]
            original = json.dumps(legacy_metadata)
            (legacy / "session.json").write_text(original)
            self.assertIn("The whisper.cpp worker is missing", reprocess(legacy).stderr)
            self.assertEqual((legacy / "session.json").read_text(), original)
            self.assertNotEqual(reprocess(legacy, "--machine-readable").returncode, 0)

    def test_ordinary_readers_reject_reserved_local_minutes_before_reading(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            nested = root / "recording/reprocessed/id"
            nested.mkdir(parents=True)
            alias = root / "alias"
            alias.symlink_to(nested)
            (root / ".recording.confidential").symlink_to("missing")
            with self.assertRaisesRegex(ValueError, "reserved for local minutes"):
                watch(alias, 0, 0, 1)
            result = subprocess.run(
                [str(APP_BINARY), "reprocess", str(alias)],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("reserved for local minutes", result.stderr)
            self.assertFalse(result.stdout)

    def test_machine_readable_start_failure_never_echoes_paths(self):
        with tempfile.TemporaryDirectory(prefix="PRIVATE_PATH") as existing:
            result = subprocess.run(
                [str(APP_BINARY), "--machine-readable", "--save", existing],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("PRIVATE_PATH", result.stdout + result.stderr)
            self.assertEqual(result.stderr, "")
            self.assertEqual(
                json.loads(result.stdout.splitlines()[-1])["status"], "failed"
            )

    def make_translation_bundle(self, root):
        repo, state, binary, resources = self.make_app_bundle(root)
        self.write_cohere_model(state)
        self.write_translation_model(state)
        (resources / "cohere_asr_worker.py").write_text(
            """\
import argparse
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
    print("UTTERANCE_BACKEND_SENTINEL", file=sys.stderr, flush=True)
    return SimpleNamespace(text="UTTERANCE_SENTINEL", segments=[])

serve(sys.stdin.buffer, sys.stdout, generate, args.language)
"""
        )
        (resources / "translate.py").write_text(
            """\
import json
import sys

print(json.dumps({"ready": True}), flush=True)
for line in sys.stdin:
    request = json.loads(line)
    if request.get("cancel"):
        continue
    print("TRANSLATION_BACKEND_SENTINEL", file=sys.stderr, flush=True)
    print(json.dumps({
        "requestId": request.get("requestId"),
        "translation": "TRANSLATION_SENTINEL",
    }), flush=True)
"""
        )
        return repo, state, binary, resources

    def test_duplex_keeps_simultaneous_requests_and_spoken_replies_on_their_side(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_translation_bundle(root)
            translator = resources / "translate.py"
            translator.write_text(
                translator.read_text().replace(
                    '"TRANSLATION_SENTINEL"',
                    'request["sourceLanguage"] + "-" + request["targetLanguage"]',
                )
            )
            directory = state / "speech/0.20.1"
            directory.mkdir(parents=True)
            for model in ("qwen3-tts-0.6b", "irodori-tts-v5-pdd4"):
                (directory / (model + ".gguf")).touch()
            worker = directory / "speech"
            worker.write_text("""#!/usr/bin/env python3
import json, sys
from pathlib import Path
english = "qwen3" in Path(sys.argv[2]).name
language, rate, expected = ("en", 24000, "ja-en") if english else ("ja", 48000, "en-ja")
print(json.dumps(dict(type="ready", protocol=4, version="0.20.1",
                      model=dict(task="synthesis", sample_rate=rate))), flush=True)
for line in sys.stdin:
    request = json.loads(line)
    assert request["language"] == language and request["text"] == expected
    assert request["id"] == "1"
    with Path(sys.argv[2]).with_suffix(".requests").open("a") as trace:
        trace.write(line)
    print(json.dumps(dict(type="chunk", id="1", seq=0, pcm="AQI=" if english else "AwQ=")), flush=True)
    print(json.dumps(dict(type="end", id="1", samples=1, stop="complete")), flush=True)
""")
            worker.chmod(0o700)
            a, b = root / "a.wav", root / "b.wav"
            self.write_test_audio(a)
            self.write_test_audio(b)

            def run(*extra):
                return subprocess.run(
                    [
                        binary,
                        "duplex",
                        "--local-file",
                        a,
                        "--peer-file",
                        b,
                        "--engine",
                        "cohere",
                        "--json",
                        *extra,
                    ],
                    env={
                        **os.environ,
                        "JIMAKU_STATE": str(state),
                        "PYTHONPATH": str(repo),
                    },
                    text=True,
                    capture_output=True,
                    timeout=15,
                )

            output = root / "out"
            result = run("--speak", "--speech-wav", output)
            self.assertEqual(result.returncode, 0, result.stderr)
            complete = [
                event
                for line in result.stdout.splitlines()
                if (event := json.loads(line))["caption"]["translationComplete"]
            ]
            self.assertCountEqual(
                [
                    (e["side"], e["from"], e["to"], e["caption"]["translation"])
                    for e in complete
                ],
                [("local", "ja", "en", "ja-en"), ("peer", "en", "ja", "en-ja")],
            )
            self.assertEqual(len(list(directory.glob("*.requests"))), 2)
            for trace in directory.glob("*.requests"):
                self.assertEqual(len(trace.read_text().splitlines()), 1)
            for name, rate, frame in (
                ("to-peer/000001-en.wav", 24000, b"\x01\x02"),
                ("to-local/000001-ja.wav", 48000, b"\x03\x04"),
            ):
                with wave.open(str(output / name)) as stream:
                    self.assertEqual(stream.getframerate(), rate)
                    self.assertEqual(stream.readframes(1), frame)
            self.assertNotEqual(run("--speak", "--speech-wav", output).returncode, 0)
            self.assertNotEqual(
                run("--speak", "--local-output", "x", "--peer-output", "y").returncode,
                0,
            )
            with wave.open(str(a), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                stream.writeframes(bytes(32000))
            result = run("--local-language", "en")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                {
                    (e["side"], e["to"])
                    for e in map(json.loads, result.stdout.splitlines())
                },
                {("peer", "en")},
            )
            translator.write_text(
                translator.read_text().replace(
                    'if request.get("cancel"):',
                    'if request["sourceLanguage"] == "en": raise SystemExit(9)\n    if request.get("cancel"):',
                )
            )
            failure = run()
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("peer", failure.stderr)

    def test_speech_requires_translation_and_does_not_mix_sinks(self):
        for args, expected in (
            (("--speak", "--to", "off"), "--speak"),
            (("--speak", "--from", "ja", "--to", "ja"), "--speak"),
            (("--speak", "--machine-readable"), "invalid_arguments"),
            (("--speak", "--check-audio"), "--speak"),
            (("--speech-output", "missing"), "--speak"),
            (("--speech-interrupt",), "--speak"),
            (("--voice-reference", "a", "--voice-transcript", "b"), "--speak"),
            (
                ("--speak", "--from", "ja", "--to", "en", "--voice-reference", "a"),
                "--voice-transcript",
            ),
            (
                (
                    "--speak",
                    "--from",
                    "en",
                    "--to",
                    "ja",
                    "--voice-reference",
                    "a",
                    "--voice-transcript",
                    "b",
                ),
                "--from ja",
            ),
            (("--speak", "--speech-wav", "out"), "--speech-wav"),
            (
                ("--speak", "--file", "a", "--speech-wav", "b", "--speech-output", "x"),
                "--speech-wav",
            ),
            (
                (
                    "--speak",
                    "--file",
                    "a",
                    "--benchmark",
                    "offline",
                    "--speech-interrupt",
                ),
                "--benchmark",
            ),
        ):
            result = subprocess.run(
                [str(APP_BINARY), "--headless", *args],
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(result.returncode, 0, args)
            if "--machine-readable" in args:
                self.assertEqual(result.stderr, "")
                self.assertEqual(json.loads(result.stdout)["reason"], expected)
            else:
                self.assertIn(expected, result.stderr, args)

    def test_final_translation_is_synthesized_once_in_a_private_pipe(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, _ = self.make_translation_bundle(root)
            runtime = state / "speech/0.20.1"
            runtime.mkdir(parents=True)
            (runtime / "qwen3-tts-0.6b.gguf").touch()
            worker = runtime / "speech"
            worker.write_text("""#!/usr/bin/env python3
import json
import sys
from pathlib import Path
assert sys.argv[1] == "worker"
print(json.dumps(dict(type="ready", protocol=4, version="0.20.1",
                      model=dict(task="synthesis", sample_rate=24000))), flush=True)
for line in sys.stdin:
    request = json.loads(line)
    with Path(__file__).with_suffix(".jsonl").open("a") as stream:
        stream.write(line)
    assert request["language"] == "en" and request["voice"] == "ryan"
    for seq in range(2):
        print(json.dumps(dict(type="chunk", id=request["id"], seq=seq, pcm="AQI=")), flush=True)
    print(json.dumps(dict(type="end", id=request["id"], samples=2, stop="complete")), flush=True)
""")
            worker.chmod(0o700)
            audio = root / "speech.wav"
            self.write_test_audio(audio)
            output = root / "wav"
            command = [
                str(binary),
                "--headless",
                "--drafts",
                "--file",
                str(audio),
                "--engine",
                "cohere",
                "--from",
                "ja",
                "--to",
                "en",
                "--json",
                "--speak",
                "--speech-wav",
                str(output),
            ]
            env = {**os.environ, "JIMAKU_STATE": str(state), "PYTHONPATH": str(repo)}
            result = subprocess.run(
                command, env=env, capture_output=True, text=True, timeout=20
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("AQI=", result.stdout + result.stderr)
            calls = worker.with_suffix(".jsonl").read_text().splitlines()
            self.assertEqual(len(calls), 1)
            self.assertEqual(json.loads(calls[0])["text"], "TRANSLATION_SENTINEL")
            wav = output / "000001-en.wav"
            with wave.open(str(wav)) as stream:
                self.assertEqual(stream.getframerate(), 24000)
                self.assertEqual(stream.readframes(2), bytes([1, 2, 1, 2]))
            previous = wav.read_bytes()
            repeat = subprocess.run(
                command, env=env, capture_output=True, text=True, timeout=20
            )
            self.assertNotEqual(repeat.returncode, 0)
            self.assertEqual(wav.read_bytes(), previous)

    def test_machine_readable_mode_is_allowlisted_and_records_schema2_coverage(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_translation_bundle(root)
            audio = root / "speech.wav"
            self.write_test_audio(audio)
            session = root / "MEETING_NAME_SENTINEL session"

            result = subprocess.run(
                [
                    str(binary),
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "en",
                    "--machine-readable",
                    "--save",
                    str(session),
                ],
                env={
                    **os.environ,
                    "JIMAKU_STATE": str(state),
                    "PYTHONPATH": str(repo),
                },
                check=False,
                capture_output=True,
                text=True,
                timeout=20,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            terminal_output = result.stdout + result.stderr
            for sentinel in (
                "UTTERANCE_SENTINEL",
                "TRANSLATION_SENTINEL",
                "UTTERANCE_BACKEND_SENTINEL",
                "TRANSLATION_BACKEND_SENTINEL",
                "MEETING_NAME_SENTINEL",
            ):
                self.assertNotIn(sentinel, terminal_output)
            self.assertEqual(result.stderr, "")

            lines = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertTrue(lines)
            for line in lines:
                self.assertEqual(line["protocol"], "jimaku-machine-readable")
                self.assertEqual(line["version"], 1)
                self.assertEqual(line["provider"], "jimaku")
            self.assertEqual(
                [line["state"] for line in lines],
                ["starting", "session_open", "running", "ended"],
            )
            terminal = lines[-1]
            self.assertEqual(terminal["status"], "complete")
            self.assertEqual(terminal["reason"], "input_processed")
            self.assertEqual(terminal["utterances"], 1)
            self.assertEqual(terminal["translations"], 1)
            self.assertEqual(terminal["inputGaps"], 0)
            self.assertEqual(terminal["unprocessedRanges"], 0)

            metadata = json.loads((session / "session.json").read_text())
            self.assertEqual(metadata["schema"], 2)
            self.assertEqual(metadata["provider"], "jimaku")
            self.assertEqual(metadata["id"], lines[1]["session"])
            for artifact in session.iterdir():
                self.assertEqual(artifact.stat().st_mode & 0o077, 0, artifact.name)
            events = [
                json.loads(line)
                for line in (session / "events.jsonl").read_text().splitlines()
            ]
            sequences = [event["seq"] for event in events]
            self.assertEqual(sequences, sorted(sequences))
            self.assertEqual(len(sequences), len(set(sequences)))
            coverage = [event for event in events if event["kind"] == "asr_coverage"]
            self.assertTrue(coverage)
            intervals = sorted((event["start"], event["end"]) for event in coverage)
            merged = []
            for start, end in intervals:
                if merged and start <= merged[-1][1] + 1e-6:
                    merged[-1][1] = max(merged[-1][1], end)
                else:
                    merged.append([start, end])
            end_events = [event for event in events if event["kind"] == "end"]
            self.assertEqual(len(end_events), 1)
            end_event = end_events[0]
            self.assertEqual(end_event["status"], "complete")
            self.assertEqual(end_event["reason"], "input_processed")
            self.assertNotIn("message", end_event)
            self.assertAlmostEqual(merged[0][0], 0.0, places=6)
            self.assertAlmostEqual(merged[-1][1], end_event["end"], places=6)
            self.assertFalse(
                [event for event in events if event["kind"] == "input_unprocessed"]
            )

            page = watch(session, 0, 0, 100)
            self.assertTrue(page["closed"])
            self.assertEqual(len(page["events"]), len(events))
            self.assertGreater(page["cursor"], 0)
            self.assertEqual(watch(session, page["cursor"], 0, 100)["events"], [])

    def test_machine_readable_worker_failure_uses_fixed_reason_without_backend_text(
        self,
    ):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_app_bundle(root)
            self.write_cohere_model(state)
            (resources / "cohere_asr_worker.py").write_text(
                """\
import json
import sys

print(json.dumps({"type": "ready", "vad_loaded": False}), flush=True)
print("FAILURE_BACKEND_SENTINEL", file=sys.stderr, flush=True)
"""
            )
            audio = root / "speech.wav"
            self.write_test_audio(audio)
            session = root / "session"

            result = subprocess.run(
                [
                    str(binary),
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "off",
                    "--machine-readable",
                    "--save",
                    str(session),
                ],
                env={
                    **os.environ,
                    "JIMAKU_STATE": str(state),
                    "PYTHONPATH": str(repo),
                },
                check=False,
                capture_output=True,
                text=True,
                timeout=20,
            )

            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("FAILURE_BACKEND_SENTINEL", result.stdout + result.stderr)
            self.assertEqual(result.stderr, "")
            lines = [json.loads(line) for line in result.stdout.splitlines()]
            terminal = lines[-1]
            self.assertEqual(terminal["state"], "ended")
            self.assertEqual(terminal["status"], "failed")
            self.assertEqual(terminal["reason"], "asr_worker_failure")

            events = [
                json.loads(line)
                for line in (session / "events.jsonl").read_text().splitlines()
            ]
            end_events = [event for event in events if event["kind"] == "end"]
            self.assertEqual(len(end_events), 1)
            self.assertEqual(end_events[0]["status"], "failed")
            self.assertEqual(end_events[0]["reason"], "asr_worker_failure")
            self.assertNotIn("message", end_events[0])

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
                    self.assertEqual(metadata["schema"], 2)
                    self.assertEqual(metadata["provider"], "jimaku")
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
            (directory / "session.json").write_text(
                '{"schema":2,"id":"test","provider":"jimaku"}'
            )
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

            legacy = directory / "legacy"
            legacy.mkdir()
            (legacy / "session.json").write_text(
                '{"schema":1,"id":"legacy","provider":"jimaku"}'
            )
            (legacy / "events.jsonl").touch()
            with self.assertRaises(ValueError):
                watch(legacy, 0, 0, 1)

            (legacy / "session.json").write_text('{"schema":1,"id":"legacy"}')
            self.assertEqual(watch(legacy, 0, 0, 1)["session"]["schema"], 1)

    def test_overlap_is_unknown_and_lookahead_uses_the_absolute_timeline(self):
        self.assertEqual(
            turns_for_span([(29.5, 30.5, 0), (30.0, 31.0, 1)], 29.8, 30.8),
            [
                {"start": 29.8, "end": 30.0, "speaker": 1},
                {"start": 30.0, "end": 30.5, "speaker": None},
                {"start": 30.5, "end": 30.8, "speaker": 2},
            ],
        )

    def interrupt_app(self, args, env, root, signum):
        """Signal only the test process after its mock worker reaches the intended phase."""
        ready = root / "worker-ready"
        os.mkfifo(ready)
        with (
            open(ready, "r+b", buffering=0) as barrier,
            subprocess.Popen(
                args,
                env={**env, "TEST_READY": str(ready)},
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            ) as app,
        ):
            try:
                self.assertTrue(
                    select.select([barrier], [], [], 8)[0], "worker did not start"
                )
                self.assertEqual(barrier.read(1), b"1")
                app.send_signal(signum)
                stdout, stderr = app.communicate(timeout=10)
                return subprocess.CompletedProcess(args, app.returncode, stdout, stderr)
            finally:
                if app.poll() is None:
                    app.kill()
                    app.communicate(timeout=5)

    def record_fixture(self, root):
        repo, state, binary, resources = self.make_app_bundle(root)
        self.write_cohere_model(state)
        (resources / "cohere_asr_worker.py").write_text(
            """import os, sys
from pathlib import Path
from types import SimpleNamespace
from runtime.cohere_asr_worker import serve
closed = (Path(os.environ["PARENT"]) / "end.json").is_file()
if closed and os.environ.get("FAIL_REPLAY"):
    sys.exit(1)
def generate(pcm, *, language, word_timestamps):
    if not closed and "TEST_READY" in os.environ:
        Path(os.environ["TEST_READY"]).write_bytes(b"1")
    return SimpleNamespace(text="replayed speech" if closed else "live speech", segments=[])
serve(sys.stdin.buffer, sys.stdout, generate, "en")
"""
        )
        audio = root / "input.wav"
        session = root / "recorded"
        args = [
            str(binary),
            "record",
            str(session),
            "--file",
            str(audio),
            "--engine",
            "cohere",
            "--from",
            "en",
            "--headless",
        ]
        env = {
            **os.environ,
            "JIMAKU_STATE": str(state),
            "PYTHONPATH": str(repo),
            "PARENT": str(session),
        }
        return state, resources, session, audio, args, env

    def test_record_closes_before_replay_and_matches_without_duplicate_stdout(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            state, resources, session, audio, args, env = self.record_fixture(root)
            (state / "voice-profile.json").touch()
            (state / "speaker-python").symlink_to(state / "python")
            model = state / "models/diarization"
            model.mkdir()
            (model / "model.safetensors").touch()
            (resources / "speakers.py").write_text("""import json, struct, sys
print('{"ready":true}',flush=True)
size, = struct.unpack("<I",sys.stdin.buffer.read(4))
assert len(sys.stdin.buffer.read(size))==size
end = size/64000
print(json.dumps(dict(start=0,end=end,turns=[dict(start=0,end=end,speaker=2)])),flush=True)
assert sys.stdin.buffer.read(4)==bytes(4)
print(json.dumps(dict(start=end,end=end,turns=[])),flush=True)
""")
            (resources / "voice_profile.py").write_text("""import struct,sys
assert sys.argv[1]=="match"
print("ready", flush=True)
size, = struct.unpack("<I",sys.stdin.buffer.read(4))
assert len(sys.stdin.buffer.read(size))==size==3*64000
print("self", flush=True)
""")
            with wave.open(str(audio), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", ""))
                stream.writeframes(array.array("h", [4000, -4000] * 24000).tobytes())
            result = subprocess.run(
                args, env=env, capture_output=True, text=True, timeout=15
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), ["live speech"])
            (child,) = (session / "reprocessed").iterdir()
            self.assertIn("自分: replayed speech", export_session(child))
            self.assertNotIn("自分", export_session(session))
            self.assertFalse((child / "audio.caf").exists())
            self.assertFalse((child / "reprocessed").exists())

    def test_record_reserved_destination_requires_status_only_capture(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            _, _, session, audio, args, env = self.record_fixture(root)
            self.write_test_audio(audio)
            (root / f".{session.name}.confidential").touch()

            def capture(*options):
                return subprocess.run(
                    [args[0], *options, *args[3:], "--to", "off"],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=15,
                )

            for options in (
                ("record", str(session)),
                ("record", "--no-reprocess", str(session)),
                ("live", "--save", str(session)),
                ("--save", str(session), "--record"),
            ):
                with self.subTest(options=options):
                    blocked = capture(*options)
                    self.assertNotEqual(blocked.returncode, 0)
                    self.assertIn("reserved for local minutes", blocked.stderr)
                    self.assertFalse(blocked.stdout)
                    self.assertFalse(session.exists())

            status_only = capture(
                "live", "--machine-readable", "--save", str(session), "--record"
            )
            self.assertEqual(status_only.returncode, 0, status_only.stdout)
            self.assertEqual(status_only.stderr, "")
            self.assertNotIn("live speech", status_only.stdout)
            self.assertEqual(
                json.loads(status_only.stdout.splitlines()[-1])["status"], "complete"
            )
            self.assertTrue((session / "audio.caf").stat().st_size)
            self.assertFalse((session / "reprocessed").exists())

    def test_record_without_reprocessing_keeps_audio_and_live_transcript(self):
        with tempfile.TemporaryDirectory() as scratch:
            _, _, session, audio, args, env = self.record_fixture(Path(scratch))
            with wave.open(str(audio), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", ""))
                stream.writeframes(array.array("h", [4000, -4000] * 24000).tobytes())
            result = subprocess.run(
                [*args, "--no-reprocess"],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((session / "audio.caf").stat().st_size)
            self.assertIn("live speech", export_session(session))
            self.assertFalse((session / "reprocessed").exists())

    def test_record_replays_only_on_intentional_stop(self):
        for signum in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
            with self.subTest(signum=signum), tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                _, _, session, audio, args, env = self.record_fixture(root)
                with wave.open(str(audio), "wb") as stream:
                    stream.setparams((1, 2, 16000, 0, "NONE", ""))
                    stream.writeframes(
                        array.array("h", [4000, -4000] * 4800 + [0] * 64000).tobytes()
                    )
                result = self.interrupt_app(args, env, root, signum)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(
                    json.loads((session / "end.json").read_text())["status"], "stopped"
                )
                self.assertEqual(
                    (session / "reprocessed").exists(), signum == signal.SIGINT
                )
                if signum == signal.SIGINT:
                    (child,) = (session / "reprocessed").iterdir()
                    self.assertIn("replayed speech", export_session(child))

    def test_replay_failure_does_not_reopen_the_original(self):
        with tempfile.TemporaryDirectory() as scratch:
            _, _, session, audio, args, env = self.record_fixture(Path(scratch))
            self.write_test_audio(audio)
            result = subprocess.run(
                args,
                env={**env, "FAIL_REPLAY": "1"},
                capture_output=True,
                text=True,
                timeout=12,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(
                json.loads((session / "end.json").read_text())["status"], "complete"
            )
            self.assertIn("live speech", export_session(session))
            (child,) = (session / "reprocessed").iterdir()
            self.assertEqual(
                json.loads((child / "end.json").read_text())["status"], "failed"
            )

    def test_sighup_marks_session_stopped_and_plain_headless_skips_blank_lines(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_app_bundle(root)
            self.write_cohere_model(state)
            (resources / "cohere_asr_worker.py").write_text(
                """import os
import sys
from pathlib import Path

Path(os.environ["TEST_READY"]).write_bytes(b"1")
sys.stdin.buffer.read(1)
"""
            )
            audio = root / "input.wav"
            self.write_test_audio(audio)
            session = root / "hangup-session"
            hangup = self.interrupt_app(
                [
                    str(binary),
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "off",
                    "--machine-readable",
                    "--save",
                    str(session),
                ],
                env={
                    **os.environ,
                    "JIMAKU_STATE": str(state),
                    "PYTHONPATH": str(repo),
                },
                root=root,
                signum=signal.SIGHUP,
            )
            self.assertEqual(hangup.stderr, "")
            terminal = json.loads(hangup.stdout.splitlines()[-1])
            self.assertEqual(terminal["status"], "stopped")
            self.assertEqual(terminal["reason"], "user_stop")
            self.assertTrue((session / "end.json").is_file())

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
responses = iter(["[音楽]", "発話本文"])

def generate(pcm, *, language, word_timestamps):
    return SimpleNamespace(text=next(responses), segments=[])

serve(sys.stdin.buffer, sys.stdout, generate, args.language)
"""
            )
            two_turns = root / "two-turns.wav"
            with wave.open(str(two_turns), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
                voice = [4000, -4000] * 4000
                samples = array.array("h", voice + [0] * 12800 + voice + [0] * 9600)
                stream.writeframes(samples.tobytes())
            headless = subprocess.run(
                [
                    str(binary),
                    "--file",
                    str(two_turns),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "off",
                    "--headless",
                ],
                env={
                    **os.environ,
                    "JIMAKU_STATE": str(state),
                    "PYTHONPATH": str(repo),
                },
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(headless.returncode, 0, headless.stderr)
            self.assertEqual(headless.stdout, "発話本文\n")

    def test_recover_seals_killed_recording_for_watch_export_and_reprocess(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            repo, state, binary, resources = self.make_app_bundle(root)
            self.write_cohere_model(state)
            (resources / "cohere_asr_worker.py").write_text(
                """import argparse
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

def generate(pcm, *, language, word_timestamps):
    if "TEST_READY" in os.environ:
        Path(os.environ["TEST_READY"]).write_bytes(b"1")
        sys.stdin.buffer.read(1)
        return SimpleNamespace(text="", segments=[])
    return SimpleNamespace(text="復旧後の再認識です", segments=[])

serve(sys.stdin.buffer, sys.stdout, generate, args.language)
"""
            )
            audio = root / "speech.wav"
            self.write_test_audio(audio)
            session = root / "PRIVATE_CRASH_SESSION"
            base_env = {
                **os.environ,
                "JIMAKU_STATE": str(state),
                "PYTHONPATH": str(repo),
            }

            killed = self.interrupt_app(
                [
                    str(binary),
                    "--file",
                    str(audio),
                    "--engine",
                    "cohere",
                    "--from",
                    "ja",
                    "--to",
                    "off",
                    "--headless",
                    "--save",
                    str(session),
                    "--record",
                ],
                env=base_env,
                root=root,
                signum=signal.SIGKILL,
            )
            self.assertEqual(killed.returncode, -signal.SIGKILL, killed.stderr)
            self.assertTrue((session / "audio.caf").is_file())
            self.assertGreater((session / "audio.caf").stat().st_size, 0)
            self.assertFalse((session / "end.json").exists())

            blocked = subprocess.run(
                [str(binary), "reprocess", str(session), "--to", "off"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(blocked.returncode, 0)

            with (session / "events.jsonl").open("ab") as journal:
                journal.write(b'{"seq":99')

            confidential_marker = root / f".{session.name}.confidential"
            confidential_marker.touch()
            guarded = subprocess.run(
                [str(binary), "recover", str(session)],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(guarded.returncode, 0)
            self.assertIn("reserved for local minutes", guarded.stderr)
            self.assertFalse((session / "end.json").exists())
            reserved = subprocess.run(
                [str(binary), "recover", str(session), "--machine-readable"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(reserved.returncode, 0)
            self.assertFalse(reserved.stderr)
            self.assertNotIn("PRIVATE_CRASH_SESSION", reserved.stdout)
            self.assertFalse((session / "end.json").exists())
            confidential_marker.unlink()

            recovered = subprocess.run(
                [str(binary), "recover", str(session), "--machine-readable"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(recovered.returncode, 0, recovered.stderr)
            self.assertEqual(recovered.stderr, "")
            self.assertNotIn("PRIVATE_CRASH_SESSION", recovered.stdout)
            lines = [json.loads(line) for line in recovered.stdout.splitlines()]
            self.assertEqual(
                [line["state"] for line in lines],
                ["starting", "session_open", "ended"],
            )
            self.assertEqual(lines[-1]["status"], "failed")
            self.assertEqual(lines[-1]["reason"], "unexpected_termination")
            self.assertGreater(lines[-1]["inputSeconds"], 0.5)

            already_closed = subprocess.run(
                [str(binary), "recover", str(session)],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotEqual(already_closed.returncode, 0)

            watched = watch(session, 0, 0, 100)
            self.assertTrue(watched["closed"])
            self.assertEqual(watched["events"][-1]["reason"], "unexpected_termination")

            reprocessed = subprocess.run(
                [str(binary), "reprocess", str(session), "--to", "off", "--json"],
                env=base_env,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(reprocessed.returncode, 0, reprocessed.stderr)
            child = next((session / "reprocessed").iterdir())
            srt = export_session(child, fmt="srt", content="source")
            self.assertIn("復旧後の再認識です", srt)


if __name__ == "__main__":
    APP_BINARY = Path(sys.argv.pop(1)).resolve()
    unittest.main()
