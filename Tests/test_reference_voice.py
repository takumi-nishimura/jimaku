"""Check the private voice worker without a model or an audio device."""

import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import reference_voice as voice
from runtime import voice_profile as profile


class ReferenceTests(unittest.TestCase):
    def test_reference_is_bounded_pcm_and_literal_utf8(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            audio = root / "reference.wav"
            text = root / "reference.txt"
            text.write_text("\ufeff今日は会議です\n", encoding="utf-8")

            def write(samples, channels=1):
                with wave.open(str(audio), "wb") as wav:
                    wav.setparams((channels, 2, 16000, 0, "NONE", ""))
                    wav.writeframes(samples)

            pcm = b"\x01\x00" * 16000
            write(pcm)
            self.assertEqual(
                voice.reference_data(audio, text), (pcm, 16000, "今日は会議です")
            )
            for data, channels in (
                (pcm[:-2], 1),
                (pcm * 31, 1),
                (bytes(len(pcm)), 1),
                (pcm * 2, 2),
            ):
                write(data, channels)
                with self.assertRaises(ValueError):
                    voice.reference_data(audio, text)
            write(pcm)
            link = root / "reference-link"
            link.symlink_to(text)
            with self.assertRaises(OSError):
                voice.reference_data(audio, link)
            for content in (b"", b" ! ", b"X\x00Y", b"x" * 4097, b"\xff"):
                text.write_bytes(content)
                with self.assertRaises(ValueError):
                    voice.reference_data(audio, text)

    def test_link_is_independent_private_and_bound_to_both_originals(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            audio, transcript = root / "source.wav", root / "source.txt"
            with wave.open(str(audio), "wb") as stream:
                stream.setparams((1, 2, 16000, 0, "NONE", ""))
                stream.writeframes(b"\x01\x00" * 16000)
            transcript.write_text("private words")
            profile.save_profile(root, [1.0] + [0.0] * 191)
            request = (
                json.dumps(dict(audio=str(audio), transcript=str(transcript))).encode()
                + b"\n"
            )
            replies = []
            profile.serve("tts-register", root, io.BytesIO(request), replies.append)
            self.assertEqual(replies, ["ready", "registered"])
            link = root / profile.TTS_LINK
            self.assertEqual(link.stat().st_mode & 0o777, 0o600)
            self.assertNotIn("private words", link.read_text())
            self.assertEqual(
                voice.linked_reference(root), voice.reference_data(audio, transcript)
            )
            profile.forget(root)
            self.assertTrue(link.exists())
            for source in (audio, transcript):
                original = source.read_bytes()
                source.write_bytes(original[:-1] + b"x")
                with self.assertRaises(ValueError):
                    voice.linked_reference(root)
                source.write_bytes(original)
            profile.save_profile(root, [1.0] + [0.0] * 191)
            profile.serve("tts-forget", root, io.BytesIO(), replies.append)
            self.assertFalse(link.exists())
            self.assertTrue(audio.exists() and transcript.exists())
            self.assertTrue((root / profile.PROFILE).is_file())
            with self.assertRaises(FileNotFoundError):
                voice.linked_reference(root)

    def test_failing_worker_does_not_print_reference_paths_or_transcript(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "PRIVATE_NAME"
            path.write_text("PRIVATE_WORDS")
            result = subprocess.run(
                [sys.executable, "-B", str(voice.__file__), "unavailable"],
                input=json.dumps(
                    dict(type="configure", audio=str(path), transcript=str(path))
                )
                + "\n",
                text=True,
                capture_output=True,
                timeout=5,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stderr, "")
            self.assertEqual(
                json.loads(result.stdout),
                {"type": "error", "reason": "invalid_reference"},
            )

    def test_cancellation_precedes_next_utterance_even_in_a_shared_read(self):
        reader, writer = os.pipe()
        replies = []

        def send(**item):
            os.write(writer, (json.dumps(item) + "\n").encode())

        def receive(**item):
            replies.append(item)
            if item["type"] == "ready":
                send(type="synthesize", id="1", language="en", text="Yes")
                send(type="cancel", id="1")
            elif item["type"] == "cancelled":
                send(type="synthesize", id="2", language="en", text="No")
            elif item["type"] == "end":
                raise EOFError

        def generate(text):
            yield bytes([1, 2])
            yield bytes([3, 4])

        try:
            with self.assertRaises(EOFError):
                voice.serve(voice.Commands(reader), generate, receive)
        finally:
            os.close(reader)
            os.close(writer)
        self.assertEqual(
            [v["type"] for v in replies],
            ["ready", "cancelled", "chunk", "chunk", "end"],
        )
        self.assertEqual([v["id"] for v in replies[1:]], ["1", "2", "2", "2"])
        self.assertEqual(replies[-1]["samples"], 2)
        self.assertEqual(replies[-1]["stop"], "complete")
        self.assertEqual(replies[2]["pcm"], "AQI=")
