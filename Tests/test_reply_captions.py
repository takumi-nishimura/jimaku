"""Score real duplex output separately from single-window speech recognition."""

import importlib.util
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks.reply_captions import prepare, score, validate_stream
from runtime.separate import FRAME, RATE


def sample(known=True, gap=-0.12):
    return dict(
        start=0,
        end=3,
        language="ja",
        enrolled=known,
        word="はい",
        gap=gap,
        primary="Please continue.",
    )


def caption(side="local", source="はい。", block=1, recovered=False):
    before = dict(side=side, estimated=True, recoveredFromSilence=recovered)
    before.update(
        {"from": "ja", "to": "en"} if side == "local" else {"from": "en", "to": "ja"}
    )
    c = dict(
        stage="final",
        block=block,
        revision=1,
        start=1.2,
        end=1.6,
        source=source,
        translationComplete=False,
    )
    return [
        {**before, "caption": c},
        {**before, "caption": {**c, "translation": "ok", "translationComplete": True}},
    ]


class ReplyCaptions(unittest.TestCase):
    def test_unknown_caption_preserves_words_without_speaker_credit(self):
        anonymous = dict(
            side="unknown", sourceOnly=True, caption=caption()[0]["caption"]
        )
        main = caption("peer", "Please continue.")
        first = main + caption()
        after = main + [anonymous]
        for known in (True, False):
            counts = score([sample(known)], first, after, unattributed=True)["counts"]
            self.assertEqual(counts["primaryMatch"]["both"], 1)
            self.assertEqual(counts["retained"]["both"], 1)
            self.assertEqual(counts["unattributedMatch"]["afterOnly"], 1)
            self.assertEqual(
                counts["match" if known else "absentText"]["beforeOnly"], 1
            )
        duplicate = score([sample()], first, first + [anonymous], unattributed=True)[
            "counts"
        ]
        self.assertEqual(duplicate["duplicateReply"]["afterOnly"], 1)
        self.assertEqual(duplicate["retained"]["beforeOnly"], 1)

    def test_only_explicit_untranslated_anonymous_events_can_skip_translation(self):
        a, b = caption()
        anonymous: dict[str, object] = dict(
            side="unknown", sourceOnly=True, caption=a["caption"]
        )
        with self.assertRaises(ValueError):
            score([sample()], [], [anonymous])
        with self.assertRaises(ValueError):
            score([sample()], [anonymous], [], unattributed=True)
        for events in (
            [{**anonymous, "side": "local"}],
            [{**anonymous, "sourceOnly": False}],
            [{**anonymous, "to": "en"}],
            [{**anonymous, "estimated": True}],
            [{**anonymous, "recoveredFromSilence": True}],
            [{**anonymous, "turnSpeech": {}}],
            [
                {
                    **anonymous,
                    "from": "ja",
                    "caption": dict(a["caption"], sourceLanguage="en"),
                }
            ],
            [{**anonymous, "caption": dict(a["caption"], start=-0.1, end=0.3)}],
            [{**anonymous, "caption": b["caption"]}],
            [{**anonymous, "caption": dict(a["caption"], translation="no")}],
            [{**anonymous, "synthesis": {}}],
            [{**anonymous, "caption": dict(a["caption"], end=3)}],
            [anonymous, anonymous],
            [a, anonymous],
        ):
            with self.subTest(events=events), self.assertRaises(ValueError):
                score([sample()], [], events, unattributed=True)

    def test_repeated_directional_blocks_cannot_hide_a_duplicate(self):
        directional = caption() + caption(block=2)
        anonymous = dict(
            side="unknown", sourceOnly=True, caption=caption()[0]["caption"]
        )
        for after in (directional, directional + [anonymous]):
            with self.subTest(count=len(after)):
                counts = score([sample()], [], after, unattributed=True)["counts"]
                self.assertEqual(counts["duplicateReply"]["afterOnly"], 1)
                self.assertEqual(counts["retained"]["neither"], 1)

    def test_split_reply_is_still_a_single_match(self):
        split = caption(source="は") + caption(source="い", block=2)
        counts = score([sample()], [], split, unattributed=True)["counts"]
        self.assertEqual(counts["duplicateReply"]["neither"], 1)
        self.assertEqual(counts["retained"]["afterOnly"], 1)

    def test_short_primary_and_reply_can_both_be_unassigned(self):
        prior = caption("peer", "Please continue.")
        primary = dict(side="unknown", sourceOnly=True, caption=prior[0]["caption"])
        reply = dict(
            side="unknown", sourceOnly=True, caption=caption(block=2)[0]["caption"]
        )
        counts = score([sample()], prior, [primary, reply], unattributed=True)["counts"]
        self.assertEqual(counts["primaryMatch"]["beforeOnly"], 1)
        self.assertEqual(counts["primaryRetained"]["both"], 1)
        self.assertEqual(counts["retained"]["afterOnly"], 1)
        duplicate = score([sample()], prior, prior + [primary], unattributed=True)[
            "counts"
        ]
        self.assertEqual(duplicate["primaryRetained"]["beforeOnly"], 1)
        solo = score([sample(gap=None)], [], [reply], unattributed=True)["counts"]
        self.assertNotIn("primaryRetained", solo)

    def test_primary_voice_cannot_count_as_the_absent_reply(self):
        first = caption("peer", "Please continue.")
        false = caption(recovered=True)
        counts = score([sample(False)], first, first + false)["counts"]
        self.assertNotIn("match", counts)
        self.assertEqual(counts["primaryMatch"]["total"], 1)
        self.assertEqual(counts["absentText"]["withOnly"], 1)
        self.assertEqual(counts["recoveredAbsent"]["withOnly"], 1)
        self.assertEqual(counts["outsiderText"]["withOnly"], 1)

    def test_voice_breakdown_preserves_totals_and_separates_the_same_name_in_two_languages(
        self,
    ):
        cases = [
            dict(sample(False), voice="C"),
            dict(sample(), voice="B", start=9, end=12),
            dict(sample(False), voice="C", language="en", start=18, end=21),
            dict(sample(False), voice="C", start=27, end=30),
        ]
        events = caption(recovered=True)
        summary = score(cases, [], events, by_voice=True)
        self.assertEqual(score(cases, [], events), {"counts": summary["counts"]})
        voices = {(v["voice"], v["language"]): v for v in summary["byVoice"]}
        self.assertEqual(len(voices), 3)
        self.assertTrue(voices["B", "ja"]["enrolled"])
        self.assertEqual(voices["B", "ja"]["counts"]["match"]["total"], 1)
        self.assertEqual(voices["C", "ja"]["counts"]["absentText"]["total"], 2)
        self.assertEqual(voices["C", "ja"]["counts"]["absentText"]["withOnly"], 1)
        self.assertEqual(voices["C", "en"]["counts"]["absentText"]["withOnly"], 0)
        for key, values in summary["counts"].items():
            for field, value in values.items():
                self.assertEqual(
                    value,
                    sum(
                        v["counts"].get(key, {}).get(field, 0) for v in voices.values()
                    ),
                )

    def test_recovered_match_must_be_on_the_reply_side_and_correct(self):
        correct = caption(recovered=True)
        for events in (
            caption("peer", "Please continue.", recovered=True) + caption(),
            caption(source="もう一度", recovered=True),
        ):
            counts = score([sample()], events, correct)["counts"]
            self.assertEqual(counts["recoveredMatch"]["withOnly"], 1)
            self.assertNotIn("recoveredAbsent", counts)

    def test_solo_outsider_can_be_captioned_on_either_side(self):
        counts = score([sample(False, None)], caption("peer", "Yes."), [])["counts"]
        self.assertNotIn("primaryMatch", counts)
        self.assertEqual(counts["absentText"]["withoutOnly"], 1)
        self.assertEqual(counts["outsiderText"]["withoutContext"], 0)

    def test_matching_text_uses_each_final_once_and_combines_fragments(self):
        a = caption(source="は")
        b = caption(source="い。", block=2)
        for e in b:
            e["caption"].update(start=1.7, end=2.0)
        counts = score([sample()], [], a + b)["counts"]
        self.assertNotIn("absentText", counts)
        self.assertEqual(counts["overlapMatch"]["withOnly"], 1)
        self.assertEqual(counts["match"]["withOnly"], 1)

    def test_do_not_drop_failed_translations_or_misrouted_updates(self):
        a, b = caption()
        for bad in (
            [a],
            [b],
            [a, a, b],
            [a, b, b],
            [a, dict(b, estimated=False)],
            [a, dict(b, to="ja")],
            [a, dict(b, caption=dict(b["caption"], translation=""))],
            [a, dict(b, caption=dict(b["caption"], source="別"))],
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                score([sample()], [], bad)
        for e in (a, b):
            e["caption"].update(start=5, end=6)
        with self.assertRaises(ValueError):
            score([sample()], [a, b], [])

    def test_mismatched_or_incomplete_stream_is_not_scored_as_silence(self):
        mixture = dict(gapFrames=0, repeatedFrames=0)
        report = dict(frames=640, sampleRate=RATE, isolation=dict(mixture=mixture))
        validate_stream(report, 640, False)
        for n, ctx in [(639, False), (640, True)]:
            with self.assertRaises(ValueError):
                validate_stream(report, n, ctx)
        mixture["gapFrames"] = 1
        with self.assertRaises(ValueError):
            validate_stream(report, 640, False)

    @unittest.skipUnless(
        importlib.util.find_spec("numpy"), "NumPy is part of the MLX runtime"
    )
    def test_file_concatenates_exact_benchmark_pcm_without_changing_frame_phase(self):
        import numpy as np
        from benchmarks.replies import fingerprint, trial
        from runtime.separate import samples

        pair = (
            ("A", "ref-a", "a", ("はい",), ("C",)),
            ("B", "ref-b", "b", ("OK",), ("D",)),
        )

        def get(i, v, text):
            return np.full(9003, (ord(v) - 60) / 100, dtype=np.float32)

        with tempfile.TemporaryDirectory() as root:
            cases, n = prepare(Path(root), pair, (-0.1,), get)
            self.assertEqual(len(cases), 8)
            with wave.open(str(Path(root) / "dialogue.wav"), "rb") as f:
                self.assertEqual(n, f.getnframes())
                x = samples(f.readframes(n))
            for c in cases:
                i = ("ja", "en").index(c["language"])
                other, _, sentence, *_ = pair[1 - i]
                audio = trial(
                    get(1 - i, other, sentence), get(i, c["voice"], c["word"]), c["gap"]
                )[0]
                start = round(c["start"] * RATE)
                self.assertEqual(start % FRAME, 0)
                self.assertEqual(
                    fingerprint(x[start : round(c["end"] * RATE)]), fingerprint(audio)
                )
