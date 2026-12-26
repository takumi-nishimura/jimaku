import contextlib
import importlib.util
import io
import json
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchmarks.asr import errors, score, summarize, units
from benchmarks.duplex import score as duplex_score
from benchmarks.duplex import turn_summary
from benchmarks.focus import score as focus_score
from benchmarks.isolation import (
    intrusion,
    overlap_gains,
    simultaneous,
    simultaneous_metrics,
    streaming,
)
from benchmarks.isolation_asr import HAAS, NANO, responses, scores
from benchmarks.replies import (
    NEW_LINES,
    RECOMBINED,
    SETS,
    check_absent,
    compare,
    fingerprint,
    long_overlap,
    measure,
    openings,
    recognition,
    recorded_clips,
    study,
    trial,
)


class CleanControl(unittest.TestCase):
    def test_same_transcription_is_independent_of_the_script(self):
        row = recognition("ja", "十時半", "10時半。", "１０時半", primary=True)
        self.assertEqual(
            row,
            dict(cleanPrimaryMatch=False, primaryMatch=False, primarySameAsClean=True),
        )
        row = recognition("en", "Yes.", "Yes!", "")
        self.assertEqual(row, dict(cleanMatch=True, match=False, sameAsClean=False))

    def test_empty_clean_transcript_cannot_count_as_preserved(self):
        for output in ("", "はい"):
            row = recognition("ja", "はい", "…", output)
            self.assertIsNone(row["sameAsClean"])
            self.assertEqual(row["match"], bool(output))


@unittest.skipUnless(
    importlib.util.find_spec("numpy"), "NumPy is part of the MLX runtime"
)
class ReplyMeasurements(unittest.TestCase):
    def test_absent_audio_is_checked_in_its_output_language_without_logging_text(self):
        import numpy as np

        rows = [
            dict(enrolled=False, gap=None, word="Yes."),
            dict(enrolled=False, gap=-0.1, word="No."),
            dict(enrolled=True, gap=None, word="Yes."),
            dict(enrolled=True, gap=-0.1, word="Yes."),
            dict(enrolled=False, gap=None, word="No."),
        ]
        both = np.ones((2, 320))
        calls = []

        def decode(sdk, model, language, windows):
            self.assertEqual(model, NANO)
            calls.append((language, len(windows)))
            return ["…", "はい"] if language == "ja" else ["Yes!", "Maybe."]

        with patch("benchmarks.replies.recognize", side_effect=decode):
            check_absent("sdk", 1, rows, [both, both, both, both, both * 0])
        self.assertEqual(calls, [("ja", 2), ("en", 2)])
        self.assertEqual(
            [row["absentASR"] for row in rows],
            [
                dict(
                    ja=dict(nonempty=False, matchesOutsider=None),
                    en=dict(nonempty=True, matchesOutsider=True),
                ),
                dict(en=dict(nonempty=True, matchesOutsider=False)),
                dict(ja=dict(nonempty=True, matchesOutsider=None)),
                {},
                {},
            ],
        )

    def test_absent_opener_is_checked_and_missing_completions_are_rejected(self):
        import numpy as np

        rows = [dict(enrolled=False, gap=0.1, sentence="こちらです")]
        outputs = [np.ones((2, 320))]
        with patch("benchmarks.replies.recognize", return_value=["こちらです．"]):
            check_absent("sdk", 0, rows, outputs)
        self.assertEqual(
            rows[0]["absentASR"], dict(ja=dict(nonempty=True, matchesOutsider=True))
        )
        with patch("benchmarks.replies.recognize", return_value=[]):
            with self.assertRaises(ValueError):
                check_absent("sdk", 0, rows, outputs)

    def test_three_speaker_control_retains_scale_and_distinguishes_suppression_from_separation(
        self,
    ):
        import numpy as np

        rng = np.random.default_rng(43)
        signals = {
            k: rng.uniform(-0.2, 0.2, 48000).astype(np.float32)
            for k in ("a", "b", "unknown")
        }
        cues = [
            dict(speaker="a", start=0.5, end=2.6, text="例"),
            dict(speaker="b", start=1.3, end=2.9, text="example"),
        ]
        inputs = []

        def run(audio, *, baseline, three_way):
            inputs.append(audio)
            if len(inputs) > 1:
                three_way.append(dict(start=6400, end=13440))
            baseline[:] = (audio, np.zeros_like(audio))
            return np.zeros_like(baseline), []

        def recognize(sdk, language, reference, windows):
            return [{"test": not w.any()} for w in windows]

        with patch("benchmarks.isolation.scores", side_effect=recognize):
            rows = simultaneous(run, signals, cues, "dummy", paired=True)
        self.assertEqual(len(rows), 11)
        self.assertEqual(len({len(x) for x in inputs}), 1)
        self.assertEqual(rows[0]["threeWayOverlap"], [])
        self.assertEqual(rows[1]["threeWayOverlap"], [dict(start=6400, end=13440)])
        self.assertIsNone(rows[0]["residualRatio"])
        self.assertNotIn("unknown", rows[0]["coefficients"])
        for i in range(1, 6):
            np.testing.assert_allclose(
                inputs[i] - inputs[0], (inputs[i + 5] - inputs[0]) / 2, atol=1e-7
            )
        for row in rows[1:]:
            self.assertGreater(row["simultaneousSamples"], 0)
            self.assertTrue(row["asr"]["a"]["test"])
            self.assertEqual(row["residualRatio"], 0)
            before = row["withoutContext"]
            self.assertFalse(before["asr"]["a"]["test"])
            self.assertTrue(before["asr"]["b"]["test"])
            self.assertAlmostEqual(before["residualRatio"], 1)
            for key in ("a", "b", "unknown"):
                np.testing.assert_allclose(row["coefficients"][key], [0, 0])
                np.testing.assert_allclose(
                    before["coefficients"][key], [1, 0], atol=1e-5
                )
        with self.assertRaises(ValueError):
            simultaneous(run, signals, cues[:1], paired=True)
        identical = np.ones((3, 1000), np.float32)
        metrics = simultaneous_metrics(identical, identical[:2], slice(0, 0))
        self.assertIsNone(metrics["coefficients"])
        self.assertIsNone(metrics["residualRatio"])

    def test_only_the_replies_change_rate_for_both_enrolled_and_outside_voices(self):
        import numpy as np

        pair, _ = SETS["base"]
        seen = {}

        def synth(side, name, line, *, wpm=None):
            seen[side, name, line] = wpm
            return np.full(800, (wpm or 100) / 1000, np.float32)

        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "paced.zip"
            with patch("benchmarks.replies.clip", side_effect=synth):
                recorded_clips(path, pair, save=True, reply_wpm=210)
            with patch("benchmarks.replies.clip", side_effect=AssertionError):
                for rate in (None, 140):
                    with self.assertRaisesRegex(ValueError, "clip set"):
                        recorded_clips(path, pair, reply_wpm=rate)
                get = recorded_clips(path, pair, reply_wpm=210)
            for side, (name, reference, sentence, words, others) in enumerate(pair):
                self.assertIsNone(seen[side, name, reference])
                for voice in (name, *others):
                    self.assertIsNone(seen[side, voice, sentence])
                    for word in words:
                        self.assertEqual(seen[side, voice, word], 210)
                        self.assertAlmostEqual(
                            get(side, voice, word)[0], 0.21, places=4
                        )

    def test_synthetic_archive_is_reusable_for_all_trial_types_without_rendering(self):
        import numpy as np

        pair, gaps = SETS["challenge"]
        rng = np.random.default_rng(72)

        def synth(*args):
            return rng.integers(-4000, 4001, 9000).astype(np.float32) / 32768

        def silent(x):
            return np.zeros((2, len(x)))

        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "synthetic.zip"
            with patch("benchmarks.replies.clip", side_effect=synth):
                first = recorded_clips(path, pair, save=True)
            with patch("benchmarks.replies.clip", side_effect=AssertionError):
                second = recorded_clips(path, pair)
                with self.assertRaises(FileExistsError):
                    recorded_clips(path, pair, save=True)
                with self.assertRaisesRegex(ValueError, "clip set"):
                    recorded_clips(path, SETS["base"][0])
                for i, (name, text, *_) in enumerate(pair):
                    np.testing.assert_array_equal(
                        first(i, name, text), second(i, name, text)
                    )
                for evaluate in (study, openings):
                    a = list(evaluate(silent, pair, gaps, source=first))
                    b = list(evaluate(silent, pair, gaps, source=second))
                    self.assertEqual(a, b)

    def test_synthetic_ids_match_pcm16_precision_and_channel_order(self):
        import numpy as np

        audio = np.array([[0.1, 0.2], [-0.1, 0.0]], np.float32)
        self.assertEqual(fingerprint(audio), fingerprint(audio.astype(float) + 1e-8))
        self.assertNotEqual(fingerprint(audio), fingerprint(audio[::-1]))
        self.assertNotEqual(fingerprint(audio), fingerprint(audio + 1 / 32768))

    def test_intrusion_pairs_each_asr_window_with_its_own_measurement(self):
        import numpy as np

        calls = []
        source = {key: np.full(16000, 0.2, np.float32) for key in "ab"}
        cues = [dict(speaker=key, start=0, end=1, text=key) for key in "ab"]

        def separate(signal, *, baseline=None, three_way):
            calls.append(len(signal))
            self.assertEqual(three_way, [])
            if baseline is not None:
                baseline[:] = signal
            return np.zeros((2, len(signal))), []

        def recognize(sdk, language, reference, windows):
            return [
                {
                    "test": dict(
                        edits=int(not x.any()), deleted=0, inserted=0, empty=not x.any()
                    )
                }
                for x in windows
            ]

        def evaluate(paired):
            output = io.StringIO()
            with (
                patch("benchmarks.isolation.SHORT_REPLIES", [("other", "yes")]),
                patch(
                    "benchmarks.isolation.render",
                    return_value=np.arange(6400, dtype="<i2"),
                ),
                patch("benchmarks.isolation.scores", side_effect=recognize),
                contextlib.redirect_stdout(output),
            ):
                intrusion(separate, source, cues, "short", sdk="dummy", paired=paired)
            return list(map(json.loads, output.getvalue().splitlines()))

        rows = evaluate(True)
        self.assertEqual(len(calls), 20)
        plain = evaluate(False)
        totals = rows[-1]["withoutContext"]
        for pair, original in zip(rows, plain, strict=True):
            before = pair.pop("withoutContext")
            self.assertEqual(pair, original)
            self.assertFalse(pair["absentAudio"])
            self.assertTrue(before["absentAudio"])
        self.assertEqual(rows[-1]["asr"]["test"]["empty"], 20)
        self.assertEqual(totals["asr"]["test"]["empty"], 0)
        self.assertEqual(rows[-1]["residualAbove10Percent"], 0)
        self.assertEqual(totals["residualAbove10Percent"], 20)

    def test_paired_trials_share_projections_and_preserve_silence_and_partial_windows(
        self,
    ):
        import numpy as np

        calls = []

        def split(signal, *, tails=None):
            calls.append(len(signal))
            return np.stack([0.73 * signal, signal * 0]), []

        model = SimpleNamespace(run=split)
        audio = np.concatenate(
            (np.zeros(3333), np.full(6400, 0.08), np.zeros(9000), np.full(32119, 0.12))
        ).astype(np.float32)
        expected = streaming(model, audio)
        initial = calls.copy()
        calls.clear()

        def evaluate(run, *args):
            output = run(audio)
            yield dict(voice="a", waveform=output)

        def refine(current, tracks, views, tails, retry, *, overlaps):
            overlaps.append((0, len(current)))
            return tracks[::-1]

        (row,) = compare(evaluate, model, refine, None, None)
        np.testing.assert_array_equal(row["withoutContext"]["waveform"], expected)
        np.testing.assert_array_equal(row["waveform"], expected[::-1])
        self.assertEqual(len(row["threeWayOverlap"]), 2)
        self.assertNotIn("threeWayOverlap", row["withoutContext"])
        self.assertEqual(calls, initial)
        with self.assertRaises(ValueError):
            streaming(model, audio, baseline=np.empty_like(expected))

    def test_paired_comparison_rejects_a_different_input_even_with_identical_metadata(
        self,
    ):
        import numpy as np

        clips = iter([np.zeros(500), np.ones(500)])

        def evaluate(run, *args):
            run(next(clips))
            yield dict(voice="a")

        with self.assertRaisesRegex(ValueError, "paired inputs"):
            list(
                compare(evaluate, SimpleNamespace(run=self.fail), self.fail, None, None)
            )

    def test_unregistered_opener_cannot_hide_under_a_correct_reply(self):
        import numpy as np

        def fake_clip(side, name, text):
            return np.full(16000, 0.1 if side else -0.1)

        pair, gaps = SETS["alternate"]
        with patch("benchmarks.replies.clip", side_effect=fake_clip):
            rows = list(openings(lambda x: np.stack([x, x * 0]), pair, gaps))
        self.assertEqual(len(rows), 30)
        self.assertEqual(sum(row["enrolled"] for row in rows), 6)
        for row in rows:
            self.assertAlmostEqual(
                row["openerGain"] + row["openerOtherGain"], 1, places=5
            )
            if row["enrolled"]:
                self.assertIsNone(row["residualRatio"])
            else:
                self.assertAlmostEqual(row["residualRatio"], 1, places=5)
                if row["language"] == "ja" or row["gap"] is None:
                    self.assertTrue(row["absentAudio"])

    def test_independent_enrollments_pair_known_and_unknown_at_every_offset(self):
        import numpy as np

        names, phrases = set(), set()
        for pair, gaps in SETS.values():
            for name, reference, sentence, words, outsiders in pair:
                self.assertNotIn(name, names)
                names.add(name)
                for phrase in (reference, sentence, *words):
                    self.assertNotIn(phrase, phrases)
                    phrases.add(phrase)
                self.assertTrue({v[0] for v in pair}.isdisjoint(outsiders))
            fake = np.linspace(-0.1, 0.1, 9600, dtype=np.float32)
            with patch("benchmarks.replies.clip", return_value=fake):
                rows = list(study(lambda x: np.zeros((2, len(x))), pair, gaps))
            self.assertEqual(len(rows), 104)
            known = [(r["word"], r["gap"]) for r in rows if r["enrolled"]]
            others = {(r["word"], r["gap"]) for r in rows if not r["enrolled"]}
            self.assertEqual(len(known), 40)
            self.assertEqual(set(known), others)

    def test_recombined_voices_use_new_lines_and_keep_both_roles_separate(self):
        previous = {
            text
            for pair, _ in SETS.values()
            for _, ref, sentence, words, _ in pair
            for text in (ref, sentence, *words)
        }
        for pair, gaps in (RECOMBINED | NEW_LINES).values():
            enrolled = {name for name, *_ in pair}
            self.assertEqual(len(enrolled), 2)
            self.assertEqual(len(gaps), 4)
            self.assertLess(gaps[1], 0)
            self.assertGreater(gaps[2], 0)
            for _, ref, sentence, words, outsiders in pair:
                self.assertTrue(enrolled.isdisjoint(outsiders))
                self.assertEqual(len(set(outsiders)), 4)
                self.assertEqual(len(words), 4)
                for text in (ref, sentence, *words):
                    self.assertNotIn(text, previous)
                    previous.add(text)
        # Include the same two voices on opposite sides of the decision.
        for cast, enrolled, outsider in (
            (SETS["challenge"], "Eddy", "Reed"),
            (RECOMBINED["train"], "Reed", "Eddy"),
            (NEW_LINES["lobby"], "Eddy", "Reed"),
        ):
            japanese = cast[0][0]
            name, _, _, _, others = japanese
            self.assertEqual(name, enrolled)
            self.assertIn(outsider, others)

    def test_additional_dialogues_use_distinct_normalized_lines(self):
        def lines(pair):
            for language, (_, ref, sentence, words, _) in zip(
                ("ja", "en"), pair, strict=True
            ):
                for text in (ref, sentence, *words):
                    yield tuple(units(text, language))

        previous = {
            line for pair, _ in (SETS | RECOMBINED).values() for line in lines(pair)
        }
        self.assertTrue(NEW_LINES.keys().isdisjoint(SETS | RECOMBINED))
        for pair, _ in NEW_LINES.values():
            for line in lines(pair):
                self.assertTrue(line)
                self.assertNotIn(line, previous)
                previous.add(line)

    def test_interference_inside_the_overlap_is_independent_of_a_silent_tail(self):
        import numpy as np

        first = np.full(16000, 0.4, np.float32)
        second = np.linspace(-0.7, 0.6, 6400, dtype=np.float32)
        _, main, reply, exclusive = trial(first, second, -0.2)
        output = 0.85 * main + 0.2 * reply
        output[exclusive] = 0
        measured = overlap_gains(first, second, -0.2, output)
        self.assertIsNotNone(measured)
        assert measured is not None
        self.assertEqual(measured["samples"], 3200)
        self.assertAlmostEqual(measured["primaryGain"], 0.85)
        self.assertAlmostEqual(measured["otherGain"], 0.2)
        for gap in (0, 0.2, -0.001):
            self.assertIsNone(overlap_gains(first, second, gap, output))
        self.assertIsNone(overlap_gains(first, second * 0, -0.2, output))
        self.assertIsNone(overlap_gains(first, first, -0.2, output))

    def test_long_overlap_reuses_the_saved_sentences_with_both_speaker_roles(self):
        import numpy as np

        pair, _ = SETS["base"]
        cast, gaps = long_overlap(pair)
        self.assertEqual(gaps, (-0.5, -0.75, -1.0, -1.25))
        for original, changed in zip(pair, cast, strict=True):
            self.assertEqual(changed[:3], original[:3])
            self.assertEqual(changed[3], (original[2],))
            self.assertEqual(changed[4], original[4])

        def sentence(side, name, text):
            self.assertEqual(text, pair[side][2])
            return np.full(24000, 0.2 if side else -0.1, np.float32)

        rows = list(
            study(
                lambda x: np.zeros((2, len(x)), np.float32),
                cast,
                gaps,
                all_offsets=True,
                source=sentence,
            )
        )
        for gap in (None, *gaps):
            batch = [row for row in rows if row["gap"] == gap]
            self.assertEqual(len(batch), 10)
            self.assertEqual(sum(row["enrolled"] for row in batch), 2)

    def test_subframe_shift_moves_both_sources_and_the_exclusive_region_together(self):
        import numpy as np

        first = np.linspace(-0.5, 0.2, 9600, dtype=np.float32)
        second = np.linspace(0.3, -0.4, 7200, dtype=np.float32)
        for gap in (None, -0.2, 0.0, 0.19):
            original = trial(first, second, gap)
            shifted = trial(first, second, gap, lead_samples=319)
            for before, after in zip(original[:3], shifted[:3], strict=True):
                np.testing.assert_array_equal(after, np.pad(before, (319, 0)))
            self.assertEqual(shifted[3].start, original[3].start + 319)
            self.assertEqual(shifted[3].stop, original[3].stop + 319)

    def test_subframe_shift_keeps_the_opener_mask_clear_of_the_reply(self):
        import numpy as np

        pair, gaps = SETS["base"]

        def source(side, voice, text):
            return np.ones(16000, np.float32)

        def leak_onset(audio):
            first = np.flatnonzero(audio)[0]
            self.assertEqual(first, 8000 + 159)
            tracks = np.zeros((2, len(audio)), np.float32)
            tracks[0, first] = audio[first]
            tracks[1, first + 16000] = 1
            return tracks

        rows = list(openings(leak_onset, pair, gaps, source=source, lead_samples=159))
        for row in rows:
            if not row["enrolled"]:
                length = 16000 + min(0, round((row["gap"] or 0) * 16000))
                self.assertAlmostEqual(row["residualRatio"], 1 / np.sqrt(length))

    def test_quiet_replies_change_only_the_reply_at_all_outsider_offsets(self):
        import numpy as np

        pair, gaps = SETS["base"]
        signal = np.linspace(-0.2, 0.2, 9600, dtype=np.float32)
        original = signal.copy()
        inputs = []

        def collect(audio):
            inputs.append(audio)
            return np.stack([audio, audio * 0])

        with patch("benchmarks.replies.clip", return_value=signal):
            rows = list(
                study(collect, pair, gaps, all_offsets=True, quiet_replies=True)
            )
        self.assertEqual(len(rows), 200)
        np.testing.assert_array_equal(signal, original)
        for row, audio in zip(rows, inputs, strict=True):
            expected = trial(original, original / 2, row["gap"])[0]
            np.testing.assert_array_equal(audio, expected)
            self.assertAlmostEqual(row["replyGain"] + row["otherGain"], 1, places=5)
        for gap in (None, *gaps):
            outsiders = [r for r in rows if not r["enrolled"] and r["gap"] == gap]
            self.assertEqual(len(outsiders), 32)

    def test_overlapping_primary_cannot_earn_reply_credit(self):
        import numpy as np

        first = np.full(16000, 0.4, dtype=np.float32)
        second = np.linspace(0.1, 0.4, 3200, dtype=np.float32)
        audio, main, reply, exclusive = trial(first, second, -0.1)
        np.testing.assert_allclose(main + reply, audio)
        leaked = np.stack((main, main + reply * 0.25))
        record = measure(leaked, 0, False, main, reply, exclusive)
        self.assertTrue(record["absentAudio"])
        self.assertAlmostEqual(record["primaryGain"], 1)
        self.assertAlmostEqual(record["replyGain"], 0)
        self.assertAlmostEqual(record["otherGain"], 0.25)
        self.assertAlmostEqual(record["residualRatio"], 0.25)
        complete = measure(np.stack((main, reply)), 1, True, main, reply, exclusive)
        self.assertFalse(complete["absentAudio"])
        self.assertAlmostEqual(complete["replyGain"], 1)
        self.assertAlmostEqual(complete["otherGain"], 0)
        self.assertIsNone(complete["residualRatio"])

    def test_solo_unknown_requires_silence_on_both_sides(self):
        import numpy as np

        audio, main, reply, exclusive = trial(None, np.ones(4000), None)
        self.assertFalse(main.any())
        for leaked in (np.stack((audio, main)), np.stack((main, audio))):
            record = measure(leaked, 0, False, main, reply, exclusive)
            self.assertTrue(record["absentAudio"])
            self.assertIsNone(record["primaryGain"])
            self.assertEqual(record["residualRatio"], 1)
        with self.assertRaises(ValueError):
            measure(np.stack((main, audio))[:, :-1], 0, False, main, reply, exclusive)


class BenchmarkTests(unittest.TestCase):
    clip = {
        "id": "short",
        "language": "ja",
        "reference": "はい",
        "start": 0.25,
        "end": 0.75,
        "sha256": "example",
    }
    stats = {
        "mode": "realtime",
        "inputSamples": 16000,
        "unprocessedSamples": 20,
        "seconds": 1.5,
    }

    def update(self, at, text, stage="draft", **fields):
        return {
            "at": at,
            "caption": {"block": 1, "source": text, "stage": stage, **fields},
        }

    def test_asr_checks_keep_empty_jobs_and_reject_swapped_or_incomplete_responses(
        self,
    ):
        ready = dict(type="ready", backend="speechcpp", live_protocol=1)
        segment = dict(type="segment", raw_text="はい", job_id=2)
        done = dict(type="chunk_done", job_id=1)
        last = dict(type="chunk_done", job_id=2)

        def decode(*items):
            return responses(b"\n".join(json.dumps(x).encode() for x in items), 2)

        self.assertEqual(decode(ready, done, segment, last), ["", "はい"])
        for items in [
            (ready, segment, done, last),
            (ready, done, segment),
            (ready, done, done),
            (ready, done, last, last),
            (done, segment, last),
        ]:
            with self.assertRaises(ValueError):
                decode(*items)

    def test_intrusion_scores_count_insertions_deletions_and_empty_text_separately(
        self,
    ):
        with patch(
            "benchmarks.isolation_asr.recognize", return_value=["Yes. Hi.", ""]
        ) as recognize:
            first, last = scores(Path("."), "en", "Yes", [None, None])
            self.assertEqual(first[NANO]["inserted"], 1)
            self.assertTrue(last[NANO]["empty"])
            self.assertEqual(last[NANO]["deleted"], 1)
            self.assertEqual(recognize.call_count, 1)
        with patch(
            "benchmarks.isolation_asr.recognize", side_effect=[["確認"], ["確認はい"]]
        ):
            (record,) = scores(Path("."), "ja", "確認", [None])
            self.assertEqual(record[NANO]["edits"], 0)
            self.assertEqual(record[HAAS]["inserted"], 2)

    def test_listener_checks_reject_wrong_routes_busy_starts_and_saved_interruptions(
        self,
    ):
        events = [
            dict(
                side="local",
                to="en",
                caption=dict(block=2, stage="final", translationComplete=True),
            )
        ]
        action = dict(
            side="local",
            block=2,
            listener="peer",
            turnSpeech="started",
            decisionSample=3840,
        )
        quiet = {"turn": {"sample": 3840, "waitFor": {"local": True, "peer": False}}}
        busy = {"turn": {"sample": 5120, "waitFor": {"local": False, "peer": True}}}
        stats = dict(frames=5121, turns=dict(predictions=4, remainder=1))
        stop = dict(action, turnSpeech="interrupted", decisionSample=5120)

        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)

            def errors(*items):
                return turn_summary(events, [quiet, busy, *items, stats], folder)[
                    "decisionErrors"
                ]

            self.assertEqual(errors(action, stop), 0)
            self.assertGreater(errors(action), 0)
            self.assertGreater(errors(action | {"decisionSample": 5120}, stop), 0)
            self.assertGreater(errors(action | {"listener": "local"}, stop), 0)
            self.assertGreater(errors(action, action, stop), 0)
            (folder / "to-peer").mkdir()
            with wave.open(str(folder / "to-peer/000002-en.wav"), "wb") as wav:
                wav.setparams((1, 2, 24000, 0, "NONE", ""))
                wav.writeframes(bytes(100))
            self.assertGreater(errors(action, stop), 0)
            self.assertEqual(errors(action), 0)

    def test_duplex_score_counts_cross_channel_and_overlap_errors_even_if_totals_match(
        self,
    ):
        reference = {"ja": "はい", "en": "Yes"}

        def reply(side, start, text):
            source, target = ("ja", "en") if side == "local" else ("en", "ja")
            return {
                "side": side,
                "from": source,
                "to": target,
                "caption": {
                    "source": text,
                    "start": start,
                    "end": start + 1,
                    "stage": "final",
                    "translationComplete": True,
                    "translation": "translated",
                },
            }

        events = [
            reply("local", 0, "はい"),
            reply("peer", 0, "はい"),
            reply("peer", 5, "yes."),
            reply("local", 10, "はい，Yes"),
        ]
        self.assertEqual(
            duplex_score(events, reference, duplicate=False),
            {"translations": 4, "unexpected": 1, "missing": 1, "mismatched": 1},
        )
        self.assertEqual(
            duplex_score(events, reference, duplicate=True)["unexpected"], 4
        )

    def test_language_metrics_retain_omissions_and_repetitions(self):
        self.assertEqual(units(" Ａ，b. ", "en"), ["a", "b"])
        self.assertEqual(units(" はい．", "ja"), ["は", "い"])
        self.assertEqual(errors(list("はいはい"), list("はい")), (2, 2, 0))
        self.assertEqual(errors(["no"], ["no", "no"]), (1, 0, 1))

    def test_focus_controls_distinguish_a_missed_target_from_an_absent_target(self):
        self.assertEqual(focus_score("確認", "", absent=False)["cer"], 1.0)
        self.assertEqual(focus_score("確認", "確認", absent=False)["cer"], 0.0)
        self.assertFalse(focus_score("確認", "…", absent=True)["otherSpeakerText"])
        self.assertTrue(focus_score("確認", "はい", absent=True)["otherSpeakerText"])

    def test_revisions_and_translation_partials_do_not_duplicate_finals(self):
        events = [
            self.update(0.5, "はえ"),
            self.update(0.75, "はい", committedSource="は"),
            self.update(1.0, "はい", "final"),
            self.update(1.12, "はい", "final", translation="Y"),
            self.update(
                1.25, "はい", "final", translation="Yes", translationComplete=True
            ),
            self.stats,
        ]
        item = score(self.clip, events)
        self.assertEqual(item["errors"], 0)
        self.assertEqual(item["finalBlocks"], 1)
        self.assertEqual(item["rewrittenChars"], 1)
        self.assertEqual(item["firstMs"], 250)
        self.assertEqual(item["stableMs"], 500)
        self.assertEqual(item["finalMs"], 250)
        self.assertEqual(item["translationMs"], 500)
        self.assertEqual(item["rtf"], 1.5)

    def test_synthesis_matches_finals_and_includes_queue_delay_only_once(self):
        update = self.update(
            1.25, "はい", "final", translation="Yes", translationComplete=True
        )
        audio = dict(
            block=1, firstChunkMs=100, queueMs=25, synthesisMs=200, audioSeconds=0.5
        )
        stats = {**self.stats, "synthesis": [audio]}
        live = score(self.clip, [update, stats], speak=True)
        self.assertEqual(live["ttsRtf"], 0.4)
        self.assertEqual(live["ttsFirstMs"], 100)
        self.assertEqual(live["ttsQueueMs"], 25)
        self.assertEqual(live["endToAudioMs"], 600)
        offline = score(self.clip, [update, {**stats, "mode": "offline"}], speak=True)
        self.assertNotIn("endToAudioMs", offline)
        for invalid in (
            [],
            [audio, audio],
            [{**audio, "block": 2}],
            [{**audio, "audioSeconds": 0}],
            [{**audio, "queueMs": 125}],
        ):
            with self.assertRaises(ValueError):
                score(self.clip, [update, {**stats, "synthesis": invalid}], speak=True)
        update["caption"]["translation"] = "..."
        score(self.clip, [update, self.stats], speak=True)
        with self.assertRaises(ValueError):
            score(self.clip, [update, stats], speak=True)

    def test_grouped_translation_has_one_audio_request_and_covers_both_sources(self):
        first = self.update(0.5, "ゆ", "final")
        second = self.update(0.9, "っくり", "final", block=2)
        translated = self.update(
            1,
            "っくり",
            "final",
            block=2,
            translation="Slowly.",
            translationComplete=True,
            translationStartBlock=1,
        )
        audio = dict(
            block=2, firstChunkMs=100, queueMs=0, synthesisMs=300, audioSeconds=1
        )
        events = [first, second, translated, {**self.stats, "synthesis": [audio]}]
        result = score({**self.clip, "reference": "ゆっくり"}, events, speak=True)
        self.assertEqual(result["errors"], 0)
        self.assertEqual(result["translationMs"], 250)
        self.assertEqual(result["endToAudioMs"], 350)
        with self.assertRaises(ValueError):
            score(self.clip, events[1:], speak=True)

    def test_drops_and_silence_are_not_zero_latency_or_excluded_from_quality(self):
        miss = score(self.clip, [self.stats])
        false_alarm = score(
            dict(self.clip, reference=""),
            [self.update(1.0, "はい", "final"), self.stats],
        )
        summary = summarize([miss, false_alarm])
        self.assertEqual(summary["dropped"], 1)
        self.assertEqual(summary["falseSpeech"], 1)
        self.assertEqual(summary["cer"], 1.0)
        self.assertNotIn("finalMs", summary)

    def test_offline_does_not_report_wall_clock_as_live_latency(self):
        result = score(
            self.clip,
            [self.update(0.02, "はい", "final"), dict(self.stats, mode="offline")],
        )
        self.assertNotIn("firstMs", result)
        self.assertNotIn("finalMs", result)

    def test_missing_end_invalid_time_or_revised_commit_fails(self):
        for invalid in (
            [],
            [self.update(2, "はい"), self.stats],
            [
                self.update(1, "はい", committedSource="はい"),
                self.update(1.2, "え"),
                self.stats,
            ],
        ):
            with self.assertRaises(ValueError):
                score(self.clip, invalid)
