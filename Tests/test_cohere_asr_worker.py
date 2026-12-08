"""Exercise the Cohere worker without MLX or model weights."""

import io
import json
import struct
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.cohere_asr_worker import infer_language, read_request, serve


def frame(job=12, *, flags=0, span=(0, 0), prompt=b"", samples=(0.5, -0.25)):
    return (
        struct.pack("<4sIIIQ", b"OPAL", job, 3, len(samples), 1_500_000_000)
        + struct.pack("<IIIIII", flags, 0, *span, len(prompt), 0)
        + prompt
        + struct.pack(f"<{len(samples)}f", *samples)
    )


def word(text, start, end):
    return {"word": text, "start": start, "end": end}


class CohereWorkerTests(unittest.TestCase):
    def run_worker(self, incoming, transcripts, language="auto"):
        calls = []
        results = iter(transcripts)

        def generate(pcm, *, language, word_timestamps):
            calls.append((pcm, language, word_timestamps))
            result = next(results)
            if isinstance(result, Exception):
                raise result
            if isinstance(result, str):
                return SimpleNamespace(text=result, segments=[])
            return SimpleNamespace(text=result["text"], segments=[result])

        outgoing = io.StringIO()
        serve(io.BytesIO(incoming), outgoing, generate, language)
        return [json.loads(line) for line in outgoing.getvalue().splitlines()], calls

    def test_opal_frame_and_jsonl_output(self):
        incoming = frame(prompt="固有名詞".encode())
        request = read_request(io.BytesIO(incoming))
        assert request is not None
        self.assertEqual(request.pcm, struct.pack("<ff", 0.5, -0.25))
        sentinel = struct.pack("<4sIIIQ", b"OPAS", 0, 0, 0, 0)
        events, calls = self.run_worker(incoming + sentinel, ["認識しました．"])
        self.assertEqual(events[0]["type"], "ready")
        self.assertEqual(events[0]["live_protocol"], 1)
        self.assertEqual(events[1]["job_id"], 12)
        self.assertEqual(events[1]["epoch"], 3)
        self.assertEqual(events[1]["raw_text"], "認識しました．")
        self.assertEqual(
            events[2],
            {"type": "chunk_done", "job_id": 12, "segments": 1, "language": "ja"},
        )
        self.assertEqual(calls, [(request.pcm, "auto", False)])

    def test_malformed_requests(self):
        for incoming in (
            b"OPAL",
            frame()[:-1],
            frame(prompt=b"\xff"),
            frame(prompt=b"x" * 4097),
            frame(prompt=b"bad\0prompt"),
            frame(flags=16 | 32),
            struct.pack("<4sIIIQ", b"OPAL", 1, 0, 480001, 0),
        ):
            with self.subTest(size=len(incoming)), self.assertRaises(ValueError):
                read_request(io.BytesIO(incoming))

    def test_script_based_language(self):
        for text, expected in (
            ("AppleのASR", "ja"),
            ("API 東京", "ja"),
            ("ﾃｽﾄ", "ja"),
            ("𠮷", "ja"),
            ("Café", "en"),
            ("ＡＳＲ", "en"),
            ("123，４５６．", None),
            ("", None),
            ("مرحبا", None),
        ):
            with self.subTest(text=text):
                self.assertEqual(infer_language(text), expected)

    def test_auto_language_cache_and_reset(self):
        events, calls = self.run_worker(
            frame(1) + frame(2) + frame(3) + frame(4, flags=8) + frame(5),
            ["", "日本語", "123", "English", "Next"],
        )
        self.assertEqual(
            [
                event.get("language")
                for event in events
                if event["type"] == "chunk_done"
            ],
            [None, "ja", None, "en", "en"],
        )
        self.assertEqual(
            [call[1] for call in calls], ["auto", "auto", "ja", "auto", "en"]
        )

    def test_explicit_language_bypasses_inference_and_reset(self):
        events, calls = self.run_worker(frame(flags=8), ["API 123"], "ja")
        self.assertEqual(events[-1]["language"], "ja")
        self.assertEqual(calls[0][1], "ja")

    def test_opal_can_use_the_language_detected_by_the_other_worker(self):
        events, calls = self.run_worker(
            frame(1) + frame(2, flags=16) + frame(3, flags=32) + frame(4, flags=8),
            ["English", "API 123", "Next", "日本語"],
        )
        self.assertEqual([call[1] for call in calls], ["auto", "ja", "en", "auto"])
        self.assertEqual(
            [event["language"] for event in events if event["type"] == "chunk_done"],
            ["en", "ja", "en", "ja"],
        )

    def test_boundary_context_uses_half_open_midpoints_and_preserves_text(self):
        for text, words, expected, language in (
            (
                "前の語。東京です。後の語。",
                [
                    word("前の語", 0.0, 0.2),
                    word("東京", 0.125, 0.375),
                    word("です", 0.5, 0.75),
                    word("後の語", 0.75, 1.0),
                ],
                "東京です。",
                "ja",
            ),
            (
                "Before, hello world! After.",
                [
                    word("Before", 0.0, 0.2),
                    word("hello", 0.125, 0.375),
                    word("world!", 0.5, 0.75),
                    word("After.", 0.75, 1.0),
                ],
                "hello world!",
                "en",
            ),
        ):
            with self.subTest(language=language):
                events, calls = self.run_worker(
                    frame(flags=3, span=(250, 875), samples=(0.0,) * 16000),
                    [{"text": text, "words": words}],
                )
                self.assertEqual(events[1]["raw_text"], expected)
                self.assertEqual(events[-1]["language"], language)
                self.assertTrue(calls[0][2])
                self.assertEqual(len(events), 3)

    def test_alignment_failure_retries_with_only_target_audio(self):
        events, calls = self.run_worker(
            frame(flags=2, span=(250, 750), samples=(0.0,) * 16000),
            [
                ValueError("Not enough audio frames for the transcript's CTC labels"),
                "本文",
            ],
        )
        self.assertEqual(events[1]["raw_text"], "本文")
        self.assertEqual(events[1]["start_s"], 0.25)
        self.assertEqual(events[1]["end_s"], 0.75)
        self.assertEqual(len(calls[1][0]), 8000 * 4)
        self.assertFalse(calls[1][2])
