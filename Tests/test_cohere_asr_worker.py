"""Exercise the Cohere worker without MLX or model weights."""

import io
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime.cohere_asr_worker import (
    BOUNDARY_CONTEXT,
    COHERE_ENGLISH,
    COHERE_JAPANESE,
    COMPLETE_FORCED_BOUNDARY,
    RECORDING,
    TimedSegment,
    Word,
    infer_language,
    main,
    read_request,
    serve,
    trim_segment,
)

FORCED_BOUNDARY_FLAGS = BOUNDARY_CONTEXT | COMPLETE_FORCED_BOUNDARY


def frame(job=12, *, flags=0, span=(0, 0), prompt=b"", samples=(0.5, -0.25)):
    return (
        struct.pack("<4sIIIQ", b"OPAL", job, 3, len(samples), 1_500_000_000)
        + struct.pack("<IIIIII", flags, 0, *span, len(prompt), 0)
        + prompt
        + struct.pack(f"<{len(samples)}f", *samples)
    )


def word(text, start, end) -> Word:
    return {"word": text, "start": start, "end": end}


class CohereWorkerTests(unittest.TestCase):
    def test_recording_pieces_keep_context_out_of_owned_text_and_flag_coarse_alignment(
        self,
    ):
        incoming = frame(
            flags=RECORDING | BOUNDARY_CONTEXT, span=(500, 5300), samples=(0.0,) * 96000
        )
        events, calls = self.run_worker(
            incoming,
            [
                {
                    "text": "前。はい。次の発話We 後。",
                    "words": [
                        word("前", 0.0, 0.4),
                        word("はい", 0.7, 1.0),
                        word("次の発話We", 1.8, 5.0),
                        word("後", 5.4, 5.9),
                    ],
                }
            ],
        )
        self.assertTrue(calls[0][2])
        self.assertEqual(events[1]["pieces"][0]["tokens"], [word("はい", 0.7, 1.0)])
        self.assertEqual(events[1]["raw_text"], "はい。次の発話We")
        self.assertEqual(events[1]["untrimmed"], "前。はい。次の発話We 後。")
        self.assertEqual(
            [part["suspect"] for part in events[1]["pieces"]], [False, True]
        )
        self.assertEqual([part["start"] for part in events[1]["pieces"]], [0.7, 1.8])

    def test_timestamp_trim_assigns_each_repeated_word_once(self):
        segment: TimedSegment = {
            "text": "very very important",
            "words": [
                word("very", 0.0, 0.3),
                word("very", 0.3, 0.6),
                word("important", 0.6, 1.0),
            ],
        }
        self.assertEqual(trim_segment(segment, 0.0, 0.3, " "), "very")
        self.assertEqual(trim_segment(segment, 0.3, 1.0, " "), "very important")

    def test_transcript_mode_reaches_model_for_normal_and_alignment_retry_requests(
        self,
    ):
        boundary = frame(
            job=13,
            flags=FORCED_BOUNDARY_FLAGS,
            span=(250, 750),
            samples=(0.0,) * 16000,
        )
        for options, expected in (
            ([], "verbatim"),
            (["--transcript-mode", "clean"], "clean"),
        ):
            with (
                self.subTest(mode=expected),
                tempfile.TemporaryDirectory() as model_dir,
            ):
                (Path(model_dir) / "config.json").touch()
                model = Mock()
                model.generate.side_effect = [
                    SimpleNamespace(text="Normal speech"),
                    ValueError("No feasible word boundary alignment"),
                    SimpleNamespace(text="Target speech"),
                ]
                modules = {
                    "numpy": SimpleNamespace(frombuffer=lambda pcm, dtype: pcm),
                    "mlx_audio.stt": SimpleNamespace(load=Mock(return_value=model)),
                }
                outgoing = io.StringIO()
                with (
                    patch.dict(sys.modules, modules),
                    patch.object(
                        sys, "argv", ["worker", "--model", model_dir, *options]
                    ),
                    patch.object(
                        sys,
                        "stdin",
                        SimpleNamespace(buffer=io.BytesIO(frame() + boundary)),
                    ),
                    patch.object(sys, "stdout", outgoing),
                    patch.object(sys, "stderr", io.StringIO()),
                ):
                    main()

                calls = model.generate.call_args_list
                self.assertEqual(
                    [
                        (call.kwargs["transcript_mode"], call.kwargs["word_timestamps"])
                        for call in calls
                    ],
                    [(expected, False), (expected, True), (expected, False)],
                )
                segments = [
                    event
                    for event in map(json.loads, outgoing.getvalue().splitlines())
                    if event["type"] == "segment"
                ]
                self.assertEqual(
                    [event["raw_text"] for event in segments],
                    ["Normal speech", "Target speech"],
                )
                self.assertEqual(
                    (segments[1]["start_s"], segments[1]["end_s"]), (0.25, 0.75)
                )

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

    def test_forced_boundary_can_complete_an_aligned_english_phrase(self):
        phrase = {
            "text": "A good thing, and we agree.",
            "words": [
                word("A", 0.1, 0.2),
                word("good", 0.2, 0.5),
                word("thing,", 0.5, 0.73),
                word("and", 0.8, 0.9),
                word("we", 0.9, 1.0),
                word("agree.", 1.0, 1.2),
            ],
        }
        for language, hint in (
            ("en", 0),
            ("auto", 0),
            ("auto", COHERE_ENGLISH),
            ("ja", 0),
        ):
            with self.subTest(language=language, hint=hint):
                events, calls = self.run_worker(
                    frame(
                        flags=FORCED_BOUNDARY_FLAGS | hint,
                        span=(0, 550),
                        samples=(0.0,) * 19200,
                    ),
                    [phrase],
                    language,
                )
                self.assertEqual(events[1]["raw_text"], "A good")
                self.assertEqual(
                    events[1].get("continuation_text"),
                    None if language == "ja" else "A good thing,",
                )
                self.assertEqual(
                    events[1].get("continuation_end_ms"),
                    None if language == "ja" else 730,
                )
                self.assertEqual(len(calls), 1)

    def test_forced_boundary_can_complete_a_japanese_phrase(self):
        phrase = {
            "text": "これは良いですが、次も確認します。",
            "words": [
                word("これは", 0.1, 0.2),
                word("良い", 0.2, 0.5),
                word("ですが", 0.5, 0.73),
                word("次も", 0.8, 0.95),
                word("確認します。", 0.95, 1.2),
            ],
        }
        for language, hint in (
            ("ja", 0),
            ("auto", 0),
            ("auto", COHERE_JAPANESE),
        ):
            with self.subTest(language=language, hint=hint):
                events, calls = self.run_worker(
                    frame(
                        flags=FORCED_BOUNDARY_FLAGS | hint,
                        span=(0, 550),
                        samples=(0.0,) * 19200,
                    ),
                    [phrase],
                    language,
                )
                self.assertEqual(events[1]["raw_text"], "これは良い")
                self.assertEqual(events[1]["continuation_text"], "これは良いですが、")
                self.assertEqual(events[1]["continuation_end_ms"], 730)
                self.assertEqual(len(calls), 1)

    def test_japanese_completion_allows_enough_pieces_for_a_verb_ending(self):
        phrase = {
            "text": "これは良いと思いますが、次も確認します。",
            "words": [
                word("これは", 0.1, 0.2),
                word("良い", 0.2, 0.5),
                word("と", 0.5, 0.62),
                word("思い", 0.62, 0.78),
                word("ます", 0.78, 0.94),
                word("が", 0.94, 1.05),
                word("次も", 1.1, 1.25),
                word("確認します。", 1.25, 1.45),
            ],
        }
        events, _ = self.run_worker(
            frame(flags=FORCED_BOUNDARY_FLAGS, span=(0, 550), samples=(0.0,) * 23200),
            [phrase],
            "ja",
        )
        self.assertEqual(events[1]["raw_text"], "これは良い")
        self.assertEqual(events[1]["continuation_text"], "これは良いと思いますが、")
        self.assertEqual(events[1]["continuation_end_ms"], 1050)

    def test_japanese_boundary_stays_put_without_a_nearby_phrase_break(self):
        head = [word("これは", 0.1, 0.2), word("良い", 0.2, 0.5)]
        for tail in (
            [word("ですが", 0.5, 0.73), word("次も", 0.8, 0.95)],
            [
                word("ですが", 0.5, 0.62),
                word("とても", 0.62, 0.8),
                word("良いです、", 0.8, 1.16),
                word("次も", 1.2, 1.3),
            ],
        ):
            with self.subTest(tail=tail):
                words = head + tail
                events, _ = self.run_worker(
                    frame(
                        flags=FORCED_BOUNDARY_FLAGS,
                        span=(0, 550),
                        samples=(0.0,) * 22400,
                    ),
                    [{"text": "".join(w["word"] for w in words), "words": words}],
                    "ja",
                )
                self.assertEqual(events[1]["raw_text"], "これは良い")
                self.assertNotIn("continuation_text", events[1])

    def test_boundary_stays_put_without_a_nearby_supported_break(self):
        head = [word("A", 0.1, 0.2), word("good", 0.2, 0.5)]
        for flags, tail in (
            (BOUNDARY_CONTEXT, [word("thing,", 0.5, 0.73), word("and", 0.8, 0.9)]),
            (FORCED_BOUNDARY_FLAGS, [word("thing,", 0.5, 0.73)]),
            (
                FORCED_BOUNDARY_FLAGS,
                [
                    word("thing", 0.5, 0.73),
                    word("indeed,", 0.8, 1.16),
                    word("and", 1.2, 1.3),
                ],
            ),
            (
                FORCED_BOUNDARY_FLAGS,
                [
                    word("thing", 0.5, 0.62),
                    word("is", 0.62, 0.7),
                    word("small", 0.7, 0.8),
                    word("enough,", 0.8, 0.9),
                    word("and", 0.9, 1.1),
                ],
            ),
            (FORCED_BOUNDARY_FLAGS, [word("Thing,", 0.5, 0.73), word("and", 0.8, 0.9)]),
        ):
            with self.subTest(flags=flags, tail=tail):
                words = head + tail
                events, _ = self.run_worker(
                    frame(flags=flags, span=(0, 550), samples=(0.0,) * 22400),
                    [{"text": " ".join(w["word"] for w in words), "words": words}],
                    "en",
                )
                self.assertEqual(events[1]["raw_text"], "A good")
                self.assertNotIn("continuation_text", events[1])

    def test_forced_boundary_emits_no_continuation_on_empty_or_unaligned_audio(self):
        request = frame(
            flags=FORCED_BOUNDARY_FLAGS, span=(0, 550), samples=(0.0,) * 16000
        )
        events, _ = self.run_worker(request, [""], "en")
        self.assertEqual([event["type"] for event in events], ["ready", "chunk_done"])

        events, calls = self.run_worker(request, ["Unaligned", "A good"], "en")
        self.assertEqual(events[1]["raw_text"], "A good")
        self.assertNotIn("continuation_text", events[1])
        self.assertEqual(len(calls[1][0]), 8800 * 4)

    def test_forced_boundary_keeps_an_existing_phrase_break(self):
        words = [
            word("That", 0.0, 0.2),
            word("works.", 0.2, 0.5),
            word("and", 0.6, 0.7),
            word("then,", 0.7, 0.8),
            word("continue.", 0.9, 1.2),
        ]
        events, _ = self.run_worker(
            frame(flags=FORCED_BOUNDARY_FLAGS, span=(0, 550), samples=(0.0,) * 19200),
            [{"text": "That works. and then, continue.", "words": words}],
            "en",
        )
        self.assertEqual(events[1]["raw_text"], "That works.")
        self.assertNotIn("continuation_text", events[1])
