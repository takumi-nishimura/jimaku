"""Reference order, short reply and spill controls without recording or MLX."""

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import setup_speakers
from runtime import speaker_context as sc
from runtime.separate import FRAME, RATE


class ContextAssets(unittest.TestCase):
    def test_readiness_checks_all_pins_without_repairing_the_installation(self):
        import hashlib

        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch)
            body = b"a" * (1024 * 1024 + 1)
            expected = hashlib.sha256(body).hexdigest()
            pins = {"model": expected, "metadata": expected}
            with patch.object(setup_speakers, "FILES", pins):
                (path / "model").write_bytes(body)
                with self.assertRaises(FileNotFoundError):
                    setup_speakers.verify(path)
                self.assertFalse((path / "metadata").exists())
                (path / "metadata").write_bytes(body)
                setup_speakers.verify(path)
                (path / "metadata").write_bytes(body[:-1])
                with self.assertRaises(ValueError):
                    setup_speakers.verify(path)
                self.assertEqual((path / "metadata").read_bytes(), body[:-1])

    def test_missing_or_modified_assets_fail_before_model_load(self):
        with tempfile.TemporaryDirectory() as scratch:
            models = Path(scratch)
            with self.assertRaises(FileNotFoundError):
                sc.load_context(models, None, [])
            folder = models / "diarization"
            folder.mkdir()
            (folder / "config.json").write_text("{}")
            with self.assertRaises(ValueError):
                sc.load_context(models, None, [])


@unittest.skipUnless(
    importlib.util.find_spec("numpy"), "NumPy is part of the MLX runtime"
)
class ContextTests(unittest.TestCase):
    def setUp(self):
        import numpy as np

        self.np = np
        self.references = [np.full(2 * RATE, a, np.float32) for a in (0.2, -0.3)]
        self.matcher = SimpleNamespace(
            references=np.eye(2), vector=lambda x: np.array([0.32, 0.15])
        )
        self.audio = np.linspace(0.05, 0.15, 11 * FRAME + 7, dtype=np.float32)
        self.blank = np.zeros((2, len(self.audio)), np.float32)

    def test_unassigned_reply_needs_two_orderings_and_an_independent_tail(self):
        np = self.np
        n = 126 * FRAME - 13
        tracks = np.zeros((2, n), np.float32)
        tracks[0, : 100 * FRAME] = 0.08
        word = slice(93 * FRAME, n)
        mix = tracks[0].copy()
        mix[word] += 0.12
        evidence = np.zeros((2, 252, 3), np.float32)
        evidence[:, :200, 0] = 0.99
        evidence[0, 186:, 1] = 0.99
        self.assertIsNone(sc.residual_reply(mix, tracks, evidence))
        # The new voice need not have an agreed identity.
        evidence[1, 186:, 2] = 0.99
        self.assertEqual(sc.residual_reply(mix, tracks, evidence), (word.start, n))
        for end in (106 * FRAME - 1, 106 * FRAME):
            result = sc.residual_reply(mix[:end], tracks[:, :end], evidence[:, :212])
            self.assertEqual(result, None if end % FRAME else (word.start, end))
        self.assertIsNone(sc.residual_reply(tracks[0], tracks, evidence))
        self.assertIsNone(sc.residual_reply(mix, tracks, None))
        evidence[:, 200:, 0] = 0.99
        self.assertIsNone(sc.residual_reply(mix, tracks, evidence))
        evidence[:, 200:, 0] = 0
        tracks[1, word] = 0.12
        self.assertIsNone(sc.residual_reply(mix, tracks, evidence))

    def test_solo_long_or_ambiguous_residual_does_not_create_a_reply(self):
        np = self.np
        tracks = np.zeros((2, 200 * FRAME), np.float32)
        tracks[1, : 100 * FRAME] = 0.15
        evidence = np.zeros((2, 400, 3), np.float32)
        evidence[:, 200:, 2] = 0.99
        for spans in [[(100, 104)], [(100, 182)], [(100, 125), (150, 180)]]:
            mix = tracks[1].copy()
            for a, b in spans:
                mix[a * FRAME : b * FRAME] = 0.2
            self.assertIsNone(sc.residual_reply(mix, tracks, evidence))
            self.assertIsNone(sc.residual_reply(mix, tracks * 0, evidence))

    def context(self, slots, current, *, anchors=(0.99, 0.99)):
        np = self.np
        orders = iter(zip(slots, current, strict=True))

        def predict(signal):
            order, target = next(orders)
            p = np.zeros((len(signal) // sc.HOP, 8))
            index = int(signal[RATE // 2] < 0)
            lead, regions = context.contexts[index]
            np.testing.assert_array_equal(signal[: len(lead)], lead)
            np.testing.assert_array_equal(
                signal[len(lead) : len(lead) + len(self.audio)], self.audio
            )
            for region, speaker, strength in zip(regions, order, anchors, strict=True):
                p[region, speaker] = strength
            p[len(lead) // sc.HOP :, target] = 0.99
            return p

        context = sc.SpeakerContext(predict, self.matcher, self.references)
        return context

    def test_reply_excerpt_check_is_level_invariant_and_never_outputs_its_padding(self):
        np = self.np
        calls = []

        def vector(x):
            calls.append(x.copy())
            return np.array([1.0, 0]) if x.sum() > 0 else np.array([0.0, 1])

        profile = sc.ReplyProfile(self.references[0], vector)
        self.assertEqual(len(calls), 12)
        self.assertAlmostEqual(profile.minimum, 0.85)
        self.assertTrue(profile.accepts(self.audio))
        self.assertTrue(profile.accepts(self.audio / 8))
        np.testing.assert_allclose(calls[-1], calls[-2])
        self.assertEqual(len(calls[-1]), len(self.audio) + 2 * RATE // 10)
        self.assertFalse(calls[-1][: RATE // 10].any())
        self.assertFalse(calls[-1][-RATE // 10 :].any())
        self.assertFalse(profile.accepts(-self.audio))
        self.assertFalse(profile.accepts(self.blank[0]))
        self.assertEqual(len(calls), 15)

    def test_reply_calibration_excludes_neighboring_enrollment_excerpts(self):
        np = self.np
        # Each local group is identical. A nearby excerpt is a poor control.
        calls = iter(np.repeat(np.eye(3), 4, axis=0))
        profile = sc.ReplyProfile(self.references[0], lambda _: next(calls))
        self.assertAlmostEqual(profile.minimum, 0.0)
        with self.assertRaises(ValueError):
            sc.ReplyProfile(self.references[0][: 19 * FRAME], self.matcher.vector)

    def test_a_few_close_excerpts_cannot_override_the_other_speakers_median(self):
        np = self.np
        context = self.context([], [])
        target, other = context.replies
        # Four strong excerpts support the top quintile but not the median.
        target.minimum = 0.4
        target.bank = np.zeros((12, 2))
        target.bank[:, 0] = 0.35
        target.bank[:4, 0] = 0.9
        other.bank = np.zeros_like(target.bank)
        other.bank[:, 0] = 0.5
        embedding = np.array([1.0, 0.0])
        with (
            patch.object(target, "embed", return_value=embedding) as encode,
            patch.object(target, "vector", return_value=embedding) as recheck,
        ):
            self.assertTrue(target.accepts(self.audio))
            self.assertFalse(target.accepts(self.audio, other=other))
            other.bank[:, 0] = 0.35
            self.assertFalse(target.accepts(self.audio, other=other))
            other.bank[:, 0] = 0.3
            self.assertTrue(target.accepts(self.audio, other=other))
            self.assertEqual(encode.call_count, 4)
            self.assertEqual(recheck.call_count, 4)
            target.minimum = 0.95
            self.assertFalse(target.accepts(self.audio, other=other))
            self.assertEqual(recheck.call_count, 4)

    def test_an_unstable_vote_at_one_encoder_offset_vetoes_the_reply(self):
        np = self.np
        target, other = self.context([], []).replies
        target.bank[:] = [1.0, 0.0]
        other.bank[:] = [0.0, 1.0]
        target.minimum = 0.5
        seen = []
        unstable = None

        def vector(audio):
            onset = np.flatnonzero(audio)[0]
            seen.append((onset, len(audio)))
            if onset == unstable:
                return np.array([0.6, 0.8])
            return np.array([1.0, 0.0])

        sound = np.tile(self.audio, 3)
        target.vector = vector
        pad = RATE // 10
        aligned = [(pad + k, len(sound) + 2 * pad) for k in (0, 40, 80, 120)]
        for lead in (7, 159, 319):
            audio = np.pad(sound, (lead, FRAME))
            original = audio.copy()
            seen.clear()
            unstable = None
            self.assertTrue(target.accepts(audio, other=other))
            self.assertEqual(seen[1:], aligned)
            for unstable, _ in aligned:
                seen.clear()
                self.assertFalse(target.accepts(audio, other=other))
                self.assertEqual(seen[-1][0], unstable)
            np.testing.assert_array_equal(audio, original)

    def test_shorter_replies_require_a_majority_for_the_other_voice(self):
        np = self.np
        target, other = self.context([], []).replies
        target.bank[:] = [1.0, 0.0]
        other.bank[:] = [0.0, 1.0]
        for dissent in range(5):
            with self.subTest(dissent=dissent):
                embeddings = [np.array([0.0, 1.0])] * dissent
                embeddings += [np.array([1.0, 0.0])] * (4 - dissent)
                with patch.object(target, "aligned", return_value=embeddings):
                    self.assertEqual(target.challenged(self.audio, other), dissent > 2)
        other.bank[:] = target.bank
        self.assertFalse(target.challenged(self.audio, other))

    def test_competing_excerpts_require_a_full_excerpt_of_new_speech(self):
        np = self.np
        for frames in (19, 20, 24, 25, 35, 36):
            with self.subTest(frames=frames):
                self.audio = np.full(45 * FRAME, 0.1, np.float32)
                self.audio[frames * FRAME :] = 0
                initial = np.zeros((2, len(self.audio)), np.float32)
                proposed = np.stack([self.audio, initial[1]])
                context = self.context([(4, 3), (1, 6)], [4, 6])
                context.replies[1].bank[:] = [1.0, 0.0]
                with (
                    patch.object(context, "reply", return_value=proposed.copy()),
                    patch.object(context.profiles[0], "withheld", return_value=None),
                ):
                    y = context.refine(self.audio, initial, [initial])
                np.testing.assert_array_equal(
                    y, initial if 20 <= frames <= 35 else proposed
                )
                self.assertFalse(initial.any())

    def test_excerpt_veto_only_applies_to_a_new_reply_and_cannot_switch_sides(self):
        np = self.np
        recovered = self.context([(4, 3), (1, 6)], [4, 6])

        def reject(x, *, other=None):
            self.assertIsNone(other)
            np.testing.assert_array_equal(x, self.audio)
            return False

        with patch.object(sc.ReplyProfile, "accepts", side_effect=reject) as check:
            y = recovered.refine(self.audio, self.blank, [self.blank])
            check.assert_called_once()
            self.assertFalse(y.any())
            self.assertFalse(self.blank.any())

        present = self.context([(4, 3), (1, 6)], [4, 6])
        prior = np.stack([self.audio, self.audio * 0])
        with patch.object(sc.ReplyProfile, "accepts", side_effect=AssertionError):
            np.testing.assert_array_equal(
                present.refine(self.audio, prior, [prior]), prior
            )

    def test_swapped_slots_and_nonzero_reference_audio_never_reach_the_output(self):
        np = self.np
        self.audio[102:247] = 0
        context = self.context([(4, 3), (1, 6)], [4, 6])
        y = context.refine(self.audio, self.blank, [self.blank])
        np.testing.assert_array_equal(y[0], self.audio)
        self.assertFalse(y[1].any())
        self.assertFalse(self.blank.any())
        self.matcher.vector = lambda x: np.array([0.2, 0.4])
        context = self.context([(4, 3), (1, 6)], [3, 1])
        y = context.refine(self.audio, self.blank, [self.blank])
        np.testing.assert_array_equal(y[1], self.audio)
        self.assertFalse(y[0].any())

    def test_unknown_slot_order_conflict_and_ambiguous_enrollment_keep_silence(self):
        for context in (
            self.context([(0, 1), (1, 0)], [7, 7]),
            self.context([(0, 1), (1, 0)], [0, 1]),
            self.context([(0, 0)], [0]),
            self.context([(0, 1)], [0], anchors=(0.99, 0.5)),
            self.context([(0, 1), (2, 2)], [0, 2]),
        ):
            self.assertFalse(context.refine(self.audio, self.blank, [self.blank]).any())
        for score in ([0.14, 0.01], [0.3, 0.35], [0.2, 0.2]):
            self.matcher.vector = lambda x: self.np.asarray(score)
            context = self.context([(0, 1), (1, 0)], [0, 0])
            self.assertFalse(context.refine(self.audio, self.blank, [self.blank]).any())

    def test_bad_scores_and_missing_final_hop_are_rejected(self):
        np = self.np
        context = self.context([], [])
        for invalid in (
            np.zeros(10),
            np.ones((10, 8)),
            np.ones((2000, 2)),
            np.full((2000, 8), np.nan),
            np.full((2000, 8), 1.01),
        ):
            with self.assertRaises(ValueError):
                sc.activity(lambda _: invalid, context.contexts[0], self.audio)

    def test_short_reply_uses_only_residual_and_vetoes_unresolved_overlap(self):
        np = self.np
        context = self.context([], [])
        scores = np.zeros((2, (len(self.audio) + sc.HOP - 1) // sc.HOP, 3))
        scores[:, :, 0:2] = 0.99
        self.assertFalse(context.reply(self.audio, self.blank, scores).any())
        separated = self.blank.copy()
        separated[1] = self.audio * 0.4
        out = context.reply(self.audio, separated, scores)
        np.testing.assert_allclose(out[0], self.audio - separated[1])
        np.testing.assert_array_equal(out[1], separated[1])
        scores[1, :, 2] = 0.8
        np.testing.assert_array_equal(
            context.reply(self.audio, separated, scores), separated
        )

    def test_three_way_overlap_needs_all_slots_in_both_orders_for_160_ms(self):
        np = self.np
        n = 54 * sc.HOP + 19
        evidence = np.full((2, 55, 3), 0.96)
        evidence[0, 0, 0] = 0
        evidence[1, 17:19, 2] = 0.1
        evidence[0, 34:36, 1] = 0.1
        self.assertEqual(
            sc.three_way_overlap(evidence, n),
            [(sc.HOP, 17 * sc.HOP), (36 * sc.HOP, n)],
        )
        self.assertEqual(sc.three_way_overlap(None, n), [])
        # Padding cannot extend the last interval across the minimum duration.
        evidence[0, 36:39, 1] = 0
        self.assertEqual(sc.three_way_overlap(evidence, n), [(sc.HOP, 17 * sc.HOP)])

    def test_three_way_warning_does_not_require_a_missing_voice_or_mutate_pcm(self):
        np = self.np
        context = self.context([], [])
        tracks = np.stack(self.references)
        evidence = np.ones((2, 200, 3))
        evidence[:, :80, 2] = 0
        spans = []
        review = SimpleNamespace()
        with patch.object(context, "observe", return_value=evidence) as observe:
            out = context.refine(
                tracks.sum(0), tracks, [tracks], overlaps=spans, review=review
            )
        observe.assert_called_once()
        self.assertIs(review.evidence, evidence)
        self.assertEqual(spans, [(80 * sc.HOP, 2 * RATE)])
        np.testing.assert_array_equal(out, tracks)

    def test_spectral_check_ignores_gain_and_rejects_unrelated_or_silent_input(self):
        np = self.np
        t = np.arange(2 * RATE) / RATE
        x = 0.15 * np.sin(2 * np.pi * 250 * t)
        y = 0.15 * np.sin(2 * np.pi * 3200 * t)
        profile = sc.VoiceProfile(x)
        self.assertTrue(profile.accepts(x[: RATE // 4] * 0.25))
        self.assertFalse(profile.accepts(y[: RATE // 4]))
        self.assertFalse(profile.accepts(x[: sc.HOP]))
        self.assertFalse(profile.accepts(x * 0))
        self.assertFalse(sc.VoiceProfile(x * 0).accepts(x))
        self.assertIsNone(profile.withheld(x))
        self.assertIsNone(profile.withheld(x * 0))
        self.assertEqual(profile.withheld(y), slice(None))

    def test_weak_spectral_match_also_requires_consistent_voiced_periods(self):
        np = self.np
        t = np.arange(RATE) / RATE

        def tone(hz):
            return 0.2 * np.sin(2 * np.pi * hz * t)

        x = tone(200)
        times, _ = sc.spectral_detail(x)
        self.assertEqual(np.median(sc.voiced_periods(x, times)), 80)
        self.assertFalse(sc.voiced_periods(x * 0, times).size)
        self.assertFalse(sc.voiced_periods(np.ones_like(x), times).size)
        noise = np.random.default_rng(22).normal(0, 0.1, len(x))
        self.assertFalse(sc.voiced_periods(noise, times).size)

        profile = sc.VoiceProfile(x)

        def transition(hz):
            return np.r_[x[: RATE // 4], tone(hz)[RATE // 4 :]]

        # The initial quarter alone is enough to pass the peak check.
        # A monotone reference has no evidence for a normal pitch excursion.
        self.assertTrue(profile.accepts(transition(230)))
        self.assertFalse(profile.accepts(transition(300)))
        self.assertIsNone(sc.VoiceProfile(noise).pitch_range)
        profile.pitch_range = None
        self.assertTrue(profile.accepts(transition(300)))

    def test_pitch_excursion_needs_duration_and_agreement_in_both_estimates(self):
        np = self.np
        enrollment = (100, 110, 120, 140, 150, 160)

        def check(typical, high, n=50):
            samples = np.full(n, RATE / typical)
            samples[-(n // 4) :] = RATE / high
            return sc.pitch_agrees(enrollment, samples, weak_match=False)

        self.assertTrue(check(115, 122, n=16))
        self.assertFalse(check(115, 122))
        self.assertFalse(check(130, 195))
        self.assertTrue(check(115, 195))
        self.assertTrue(check(121, 122))
        self.assertTrue(check(100, 150))
        self.assertTrue(check(110, 135, n=400))

    def test_a_few_high_peaks_do_not_exempt_a_reply_from_the_pitch_check(self):
        np = self.np
        profile = sc.VoiceProfile(self.references[0])
        profile.bank = np.array([[1.0, 0.0]])
        profile.typical = 0.83
        profile.minimum = 0.78
        profile.pitch_range = np.array([140, 140, 140, 140, 140, 140])
        scores = np.r_[np.full(29, 0.75), np.full(11, 0.91)]
        frames = np.column_stack([scores, np.sqrt(1 - scores**2)])
        with (
            patch.object(sc, "spectral_detail", return_value=(np.arange(40), frames)),
            patch.object(sc, "voiced_periods", return_value=np.full(40, RATE / 110)),
        ):
            self.assertFalse(profile.accepts(self.audio))
            profile.typical = 0.7
            self.assertTrue(profile.accepts(self.audio))

    def test_sustained_matching_speech_survives_a_register_change_but_not_a_weak_match(
        self,
    ):
        np = self.np
        t = np.arange(2 * RATE) / RATE
        x = 0.2 * np.sin(2 * np.pi * 250 * t)
        profile = sc.VoiceProfile(x)
        profile.pitch_range = np.array([120, 130, 135, 140, 145, 150])
        profile.typical = 0.8
        # The two clips have equal pitch and matching spectral content.
        self.assertTrue(profile.accepts(x[:RATE]))
        self.assertFalse(profile.accepts(x[: RATE // 4]))
        # Silence must not qualify a brief reply as sustained speech.
        self.assertFalse(profile.accepts(np.pad(x[: RATE // 4], RATE)))
        # A few locally matching peaks do not suffice for a whole utterance.
        other = 0.2 * np.sin(2 * np.pi * 460 * t)
        fragment = np.r_[x[: RATE // 2], other[RATE // 2 :]]
        self.assertFalse(profile.accepts(fragment))
        track = np.r_[x[:RATE], np.zeros(6 * FRAME), x[: RATE // 4]]
        cut = profile.withheld(track)
        self.assertEqual(cut, slice(RATE + 6 * FRAME, None))

    def interrupted_pair(self):
        np = self.np
        context = self.context([], [])
        self.matcher.vector = lambda x: (
            np.array([0.9, 0.1]) if x.sum() > 0 else np.array([0.1, 0.9])
        )
        context.profiles = tuple(
            SimpleNamespace(accepts=lambda x: True, withheld=lambda x, **kw: None)
            for _ in range(2)
        )
        tracks = np.zeros((2, 160 * FRAME), np.float32)
        tracks[0, : 60 * FRAME] = 0.2
        tracks[1, 60 * FRAME :] = -0.1
        evidence = np.zeros((2, 320, 3))
        evidence[:, :220, 0] = 0.99
        evidence[:, 120:, 1] = 0.99
        projection = np.zeros_like(tracks)
        projection[0, : 90 * FRAME] = 0.15
        return context, tracks, evidence, projection

    def test_pair_extension_preserves_the_original_and_excludes_raw_tails(self):
        np = self.np
        context, tracks, evidence, projection = self.interrupted_pair()
        original = tracks.copy()
        calls = []

        def retry(*, short):
            calls.append(short)
            return (projection * 0 if short else projection), np.ones_like(tracks)

        result = context.complete_pair(tracks.sum(0), tracks, original, evidence, retry)
        self.assertEqual(calls, [False, True])
        np.testing.assert_array_equal(tracks, original)
        expected = original.copy()
        expected[0, 60 * FRAME : 90 * FRAME] = 0.15
        np.testing.assert_array_equal(result, expected)
        # The leading boundary must work for the other speaker as well.
        rev = -tracks[::-1, ::-1]
        result = context.complete_pair(
            rev.sum(0),
            rev,
            rev,
            evidence[:, ::-1, [1, 0, 2]],
            lambda *, short: (-projection[::-1, ::-1], None),
        )
        np.testing.assert_array_equal(result, -expected[::-1, ::-1])

    def test_pair_ending_requires_residual_agreement_and_continuous_support(self):
        np = self.np
        context, tracks, evidence, projection = self.interrupted_pair()
        other = tracks[1]
        tail = np.full_like(other, 0.01)
        support = np.repeat(evidence[:, :, 0].min(0), sc.HOP)
        start = 90 * FRAME
        for strength, confidence, length in (
            (1.2, 0.99, RATE // 4),
            (1.0, 0.9, 0),
            (-1, 0.99, 0),
            (3, 0.99, 0),
        ):
            with self.subTest(strength=strength, confidence=confidence):
                part = projection[0].copy()
                support[start + FRAME] = confidence
                context.pair_ending(
                    other + strength * tail, other, part, tail, len(part), support
                )
                expected = projection[0].copy()
                expected[start : start + length] = tail[start : start + length]
                np.testing.assert_array_equal(part, expected)
        # A turn boundary is a tighter limit than the maximum tail duration.
        part = projection[0].copy()
        context.pair_ending(other + tail, other, part, tail, start + FRAME, support)
        np.testing.assert_array_equal(part[start : start + FRAME], tail[:FRAME])
        self.assertFalse(part[start + FRAME :].any())

    def test_pair_requires_one_sustained_overlap_and_unmodified_assignments(self):
        context, tracks, evidence, projection = self.interrupted_pair()

        def no_retry(*, short):
            self.fail("an ambiguous or finished pair must not trigger a new separation")

        short = evidence.copy()
        short[1, 169:, 0] = 0.85
        unknown = evidence.copy()
        unknown[0, 180, 2] = 0.2
        multiple = evidence.copy()
        multiple[:, :55, 1] = 0.99
        for scores in [None, short, unknown, multiple]:
            with self.subTest(none=scores is None):
                result = context.complete_pair(
                    tracks.sum(0), tracks, tracks, scores, no_retry
                )
                self.assertIs(result, tracks)
        result = context.complete_pair(
            tracks.sum(0), tracks, projection, evidence, no_retry
        )
        self.assertIs(result, tracks)
        # A pause with speech on both sides is not a missing boundary.
        tracks[0, 105 * FRAME : 110 * FRAME] = 0.2
        result = context.complete_pair(
            tracks.sum(0), tracks, tracks, evidence, no_retry
        )
        self.assertIs(result, tracks)

    def test_a_weak_other_assignment_or_a_long_single_estimate_cannot_extend_the_pair(
        self,
    ):
        context, tracks, evidence, projection = self.interrupted_pair()
        tracks[1, 60 * FRAME : 100 * FRAME] = 0.05
        result = context.complete_pair(
            tracks.sum(0),
            tracks,
            tracks,
            evidence,
            lambda **kw: self.fail("the other voice changed at the start"),
        )
        self.assertIs(result, tracks)
        tracks[1, 60 * FRAME : 100 * FRAME] = -0.1
        tracks[0, 40 * FRAME :] = 0
        result = context.complete_pair(
            tracks.sum(0),
            tracks,
            tracks,
            evidence,
            lambda *, short: (projection * 0 if short else projection, tracks * 0),
        )
        self.assertIs(result, tracks)

    def test_a_muted_pair_side_requires_a_solo_anchor_and_agreeing_histories(self):
        np = self.np
        context, tracks, evidence, projection = self.interrupted_pair()
        audio = tracks.sum(0)
        tracks[0] = 0
        for end in (0, 45, 90):
            second = projection.copy()
            second[0, end * FRAME :] = 0
            result = context.complete_pair(
                audio,
                tracks,
                tracks,
                evidence,
                lambda *, short: (second if short else projection, None),
            )
            expected = tracks.copy()
            if end == 90:
                expected[0] = projection[0]
            np.testing.assert_array_equal(result, expected)
        # Even two agreeing retries cannot create their own anchor.
        audio[: 21 * FRAME] = 0
        result = context.complete_pair(
            audio,
            tracks,
            tracks,
            evidence,
            lambda **kw: self.fail("the isolated passage is under 800 ms"),
        )
        self.assertIs(result, tracks)

    def test_a_long_existing_projection_needs_a_separate_solo_match(self):
        context, tracks, evidence, projection = self.interrupted_pair()
        evidence[:, 50:, 1] = 0.99
        tracks[0] = projection[0]
        audio = tracks.sum(0)

        def confirmed(original=tracks):
            return context.confirm_projection(
                audio, tracks[0], 0, lambda: evidence, original
            )

        self.assertTrue(confirmed())
        self.assertFalse(confirmed(tracks * 0))
        evidence[:, 48:50, 1] = 0.99
        self.assertFalse(confirmed())
        evidence[:, 48:50, 1] = 0
        context.profiles[0].accepts = lambda x: False
        self.assertFalse(confirmed())

    def test_low_register_ending_needs_spectral_and_pitch_support(self):
        np = self.np
        profile = sc.VoiceProfile(self.references[0])
        profile.bank = np.array([[1.0, 0.0]])
        profile.lower = 0.76
        profile.minimum = 0.8
        profile.pitch_range = np.array([70, 80, 90, 100, 110, 115])
        frames = np.tile([0.82, 0.0], (50, 1))
        with (
            patch.object(sc, "spectral_detail", return_value=(np.arange(50), frames)),
            patch.object(sc, "voiced_periods") as measure,
        ):

            def check():
                return profile.accepts(self.audio, low_ending=True)

            measure.return_value = np.full(48, RATE / 78)
            self.assertTrue(check())
            frames[:30, 0] = 0.7
            self.assertFalse(check())
            frames[:, 0] = 0.82
            for hz in (65, 120):
                measure.return_value = np.full(48, RATE / hz)
                self.assertFalse(check())
            measure.return_value = np.full(10, RATE / 78)
            self.assertFalse(check())
            profile.pitch_range = None
            self.assertFalse(check())

    def test_low_ending_keeps_only_existing_speech_up_to_the_first_conflict(self):
        np = self.np
        context = self.context([], [])
        cut = slice(57 * FRAME, None)
        signal = np.full(97 * FRAME, 0.2, np.float32)
        signal[50 * FRAME : cut.start] = 0
        tracks = np.stack([signal, signal * 0])
        evidence = np.zeros((2, 194, 3))
        evidence[:, :, 0] = 0.99
        with (
            patch.object(context.profiles[0], "accepts", return_value=True) as profile,
            patch.object(context, "matches_solo", return_value=True) as match,
            patch.object(context.replies[0], "accepts", return_value=True) as reply,
        ):

            def keep():
                return context.low_ending(
                    tracks, 0, signal, cut, lambda: evidence
                ).start

            self.assertEqual(keep(), len(signal))
            self.assertTrue(profile.call_args.kwargs["low_ending"])
            self.assertIs(reply.call_args.kwargs["other"], context.replies[1])
            for vote in (profile, match, reply):
                vote.return_value = False
                self.assertEqual(keep(), cut.start)
                vote.return_value = True
            evidence[1, 170, 2] = 0.1
            self.assertEqual(keep(), 85 * FRAME)
            evidence[1, 170, 2] = 0
            tracks[0, 86 * FRAME] = 0
            self.assertEqual(keep(), 86 * FRAME)
            tracks[0, 76 * FRAME] = 0
            self.assertEqual(keep(), cut.start)
            tracks[0] = signal
            # A competing voice, a break in support or a longer pause must veto.
            for slot, score in [(1, 0.1), (2, 0.1), (0, 0.9)]:
                previous = evidence[1, 108, slot]
                evidence[1, 108, slot] = score
                self.assertEqual(keep(), cut.start)
                evidence[1, 108, slot] = previous
            signal[48 * FRAME : 50 * FRAME] = 0
            self.assertEqual(keep(), cut.start)

    def test_post_overlap_ending_is_checked_on_unchanged_solo_samples_only(self):
        np = self.np
        context, tracks, evidence, _ = self.interrupted_pair()
        cut = slice(130 * FRAME, None)
        audio = tracks.sum(0)
        track = tracks[1].copy()
        with patch.object(context, "confirm_reply", return_value=True) as confirm:

            def check():
                return context.confirm_ending(
                    audio, tracks, 1, track, cut, lambda: evidence
                )

            self.assertTrue(check())
            signal, pair, side, scores, active = confirm.call_args.args
            self.assertEqual(side, 1)
            np.testing.assert_array_equal(signal, audio[cut])
            np.testing.assert_array_equal(pair, tracks[:, cut])
            np.testing.assert_array_equal(scores, evidence[:, 260:])
            self.assertTrue(active.all())
            evidence[0, 275, 2] = 0.1
            self.assertFalse(check())
            evidence[0, 275, 2] = 0
            track[cut] *= 0.9
            self.assertFalse(check())
            confirm.assert_called_once()

    def test_rechecking_a_distorted_projection_never_substitutes_input_audio(self):
        np = self.np
        context = self.context([], [])
        t = np.arange(5 * RATE // 4 + 57) / RATE
        audio = 0.2 * np.sin(2 * np.pi * 230 * t)
        first = audio * 0.75
        tracks = np.stack([first, first * 0])
        scores = np.zeros((2, len(t) // sc.HOP + 1, 3))
        scores[:, :, 0] = 1
        self.matcher.vector = lambda x: np.array([0.7, 0.1])
        profile = context.profiles[0]
        with (
            patch.object(profile, "accepts", side_effect=lambda x: x.max() > 0.18),
            patch.object(context, "observe", return_value=scores) as observe,
        ):
            restored = context.refine(audio, tracks, [tracks])
            np.testing.assert_array_equal(restored, tracks)
            observe.assert_called_once()
            # Overlap is allowed only while both orders still hear the owner.
            scores[:, -28:, 2] = 1
            np.testing.assert_array_equal(
                context.refine(audio, tracks, [tracks]), tracks
            )
            scores[1, -12:, 0] = 0
            self.assertFalse(context.refine(audio, tracks, [tracks]).any())
            scores[1, -12:, 0] = 1
            scores[:, -28:, 2] = 0
            # Competition in either reference order rules out a solo check.
            scores[0, :60, 2] = 1
            self.assertFalse(context.refine(audio, tracks, [tracks]).any())
            scores[0, :60, 2] = 0
            self.assertFalse(context.refine(audio, -tracks, [-tracks]).any())
            self.matcher.vector = lambda x: np.array([0.48, 0.1])
            self.assertFalse(context.refine(audio, tracks, [tracks]).any())
        np.testing.assert_array_equal(tracks[0], first)

    def test_a_verified_core_cannot_vouch_for_an_appended_reply(self):
        np = self.np
        profile = sc.VoiceProfile(self.references[0])
        reply = np.full(12 * FRAME, 0.1)
        x = np.r_[np.full(RATE, 0.2), np.zeros(6 * FRAME), reply]
        with patch.object(profile, "accepts", return_value=False):
            self.assertEqual(
                profile.withheld(x, confirm=lambda: True), slice(RATE + 6 * FRAME, None)
            )
            self.assertEqual(profile.withheld(reply, confirm=self.fail), slice(None))

    def test_an_already_assigned_reply_can_be_confirmed_but_never_reconstructed(self):
        np = self.np
        context = self.context([], [])
        t = np.arange(32 * FRAME) / RATE
        own = 0.14 * np.sin(2 * np.pi * 220 * t)
        peer = 0.1 * np.sin(2 * np.pi * 450 * t)
        audio = own + peer
        tracks = np.stack([own, peer])
        evidence = np.zeros((2, 64, 3))
        evidence[:, :, :2] = 0.98
        self.matcher.vector = lambda x: np.array([0.64, 0.12])
        with (
            patch.object(context, "observe", return_value=evidence),
            patch.object(
                context.profiles[0], "accepts", side_effect=lambda a: a.max() > 0.17
            ),
            patch.object(context.profiles[1], "accepts", return_value=True),
        ):

            def apply():
                return context.refine(audio, tracks, [tracks])[0]

            np.testing.assert_array_equal(apply(), own)
            evidence[0, 30:32, 2] = 0.25
            self.assertFalse(apply().any())
            evidence[0, 30:32, 2] = 0
            evidence[1, :, 1] = 0.01
            self.assertFalse(apply().any())
            evidence[1, :, 1] = 0.98
            self.matcher.vector = lambda x: np.array(
                [0.45 if x.max() > 0.17 else 0.64, 0.12]
            )
            self.assertFalse(apply().any())
            self.matcher.vector = lambda x: np.array(
                [0.45 if x.max() < 0.17 else 0.64, 0.12]
            )
            self.assertFalse(apply().any())
            np.testing.assert_array_equal(tracks[0], own)

    def test_isolated_weak_reply_needs_two_matches_and_at_most_one_frame_of_overhang(
        self,
    ):
        np = self.np
        context = self.context([], [])
        t = np.arange(32 * FRAME) / RATE
        own = np.sin(2 * np.pi * 200 * t)
        audio = 0.2 * own
        masked = 0.07 * (own + 0.65 * np.sin(2 * np.pi * 400 * t))
        tracks = np.stack([masked, masked * 0])
        evidence = np.zeros((2, 64, 3))
        evidence[:, :, 0] = 0.98
        self.matcher.vector = lambda x: np.array([0.64, 0.12])
        with (
            patch.object(context, "observe", return_value=evidence),
            patch.object(
                context.profiles[0], "accepts", side_effect=lambda a: a.max() > 0.17
            ),
            patch.object(context.replies[0], "accepts", return_value=True) as verify,
        ):

            def apply():
                return context.refine(audio, tracks, [tracks])[0]

            np.testing.assert_array_equal(apply(), masked)
            self.assertEqual(verify.call_count, 2)
            for call in verify.call_args_list:
                self.assertIs(call.kwargs["other"], context.replies[1])
            evidence[1, -2:, 0] = 0.75
            np.testing.assert_array_equal(apply(), masked)
            evidence[1, -4:, 0] = 0.75
            self.assertFalse(apply().any())
            evidence[1, :, 0] = 0.98
            for slot in (1, 2):
                evidence[0, 20, slot] = 0.05
                self.assertFalse(apply().any())
                evidence[0, 20, slot] = 0
            evidence[:, 4:6, 0] = 0.3
            self.assertFalse(apply().any())
            evidence[:, :, 0] = 0.98
            tracks[1, 20] = 0.1
            self.assertFalse(apply().any())
            tracks[1, 20] = 0
            for votes in ([False], [True, False]):
                verify.side_effect = votes
                self.assertFalse(apply().any())
            np.testing.assert_array_equal(tracks[0], masked)

    def test_short_rejection_cannot_change_sides_or_erase_a_verified_leading_turn(self):
        np = self.np
        t = np.arange(2 * RATE) / RATE
        first = 0.15 * np.sin(2 * np.pi * 250 * t)
        other = 0.15 * np.sin(2 * np.pi * 3200 * t)
        context = self.context([], [])
        context.profiles = tuple(sc.VoiceProfile(x) for x in (first, other))
        burst = other[: 20 * FRAME]
        # A rejected portion must not be fed back to residual matching.
        x = np.concatenate([first[:RATE], np.zeros(4 * FRAME), burst])
        tracks = np.stack([x, np.pad(burst, (0, len(x) - len(burst)))])
        before = tracks.copy()
        y = context.refine(x, tracks, [tracks])
        np.testing.assert_array_equal(tracks, before)
        np.testing.assert_array_equal(y[0, :RATE], first[:RATE])
        np.testing.assert_array_equal(y[1], tracks[1])
        self.assertFalse(y[:, -len(burst) :].any())
        both = np.stack([burst, burst])
        y = context.refine(burst, both, [both])
        self.assertFalse(y[0].any())
        np.testing.assert_array_equal(y[1], burst)

    def test_a_new_candidate_cannot_claim_the_original_projection_exception(self):
        np = self.np
        context = self.context([], [])
        audio = np.full(30 * FRAME, 0.2, np.float32)
        initial = np.zeros((2, len(audio)), np.float32)
        proposed = np.stack([audio, audio * 0])
        evidence = np.zeros((2, 60, 3))
        evidence[:, :, 0] = 1
        with (
            patch.object(context, "observe", return_value=evidence),
            patch.object(context, "reply", return_value=proposed),
            patch.object(context.profiles[0], "accepts", return_value=False),
            patch.object(context, "confirm_reply", side_effect=AssertionError),
        ):
            self.assertFalse(context.refine(audio, initial, [initial]).any())

    def test_duration_limits_prevent_matching_fragments_and_bound_reference_work(self):
        np = self.np
        context = self.context([], [])
        for n in (7, 36, 75):
            x = np.full(n * FRAME, 0.15)
            scores = np.zeros((2, n * 2, 3))
            scores[:, :, 0] = 1
            self.assertFalse(context.reply(x, np.zeros((2, len(x))), scores).any())
        long = np.pad(self.references[0], (6 * RATE, 12 * RATE))
        self.assertEqual(len(sc.reference(long)), 2 * RATE)
        self.assertEqual(len(sc.reference(np.ones(30 * RATE))), 5 * RATE)
        with self.assertRaises(ValueError):
            sc.reference(np.zeros(2 * RATE))

    def test_impostor_inside_a_brief_reply_cannot_borrow_surrounding_support(self):
        np = self.np
        context = self.context([], [])
        scores = np.zeros((2, 23, 3))
        scores[:, :, 0] = 0.99
        scores[0, 10, 2] = 0.85
        self.assertFalse(context.reply(self.audio, self.blank, scores).any())
        scores[0, 10, 2] = 0
        scores[0, 10, 0] = 0
        output = context.reply(self.audio, self.blank, scores)
        self.assertTrue(output[0].any())
        self.assertFalse(output[0, 10 * sc.HOP : 11 * sc.HOP].any())

    def test_near_tie_needs_a_second_match_without_padding_the_output(self):
        np = self.np
        scores = np.zeros((2, 23, 3))
        scores[:, :, 0] = 0.99
        context = self.context([], [])
        self.matcher.vector = (
            lambda x: np.array([0.24, 0.16]) if x.ndim == 1 else np.array([0.24, 0.26])
        )
        output = context.reply(self.audio, self.blank, scores)
        np.testing.assert_array_equal(output[0], self.audio)
        self.matcher.vector = (
            lambda x: np.array([0.24, 0.16]) if x.ndim == 1 else np.array([0.24, 0.32])
        )
        self.assertFalse(context.reply(self.audio, self.blank, scores).any())

    def test_a_short_residual_needs_a_stable_match_even_with_a_clear_first_choice(self):
        np = self.np
        scores = np.zeros((2, 23, 3))
        scores[:, :, 0] = 0.96
        context = self.context([], [])
        for second in ([0.14, 0.10], [0.25, 0.28]):
            self.matcher.vector = lambda x: np.array(
                second if x.ndim == 1 else [0.32, 0.11]
            )
            self.assertIs(context.reply(self.audio, self.blank, scores), self.blank)
        self.matcher.vector = lambda x: np.array([0.32, 0.11])
        scores[0, :, 2] = 0.08
        self.assertIs(context.reply(self.audio, self.blank, scores), self.blank)
        scores[0, :, 2] = 0.01
        np.testing.assert_array_equal(
            context.reply(self.audio, self.blank, scores)[0], self.audio
        )

    def test_long_extension_requires_existing_voice_and_independent_support(self):
        np = self.np
        full = np.ones((2, 80 * FRAME), dtype=np.float32) * 0.1
        tracks = full.copy()
        tracks[1] = 0
        tracks[0, 40 * FRAME :] = 0
        scores = np.zeros((2, 160, 3))
        scores[:, :, 0] = 1
        scores[0, 110:, 0] = 0.1
        views = [full, tracks, tracks]
        output = sc.reconcile(tracks, views, scores)
        np.testing.assert_array_equal(output[0, : 55 * FRAME], full[0, : 55 * FRAME])
        self.assertFalse(output[0, 55 * FRAME :].any())
        self.assertFalse(output[1].any())
        # A view that keeps an intruder after the boundary is unusable for recovery.
        scores[:, 110:, 2] = 0.95
        np.testing.assert_array_equal(sc.reconcile(tracks, views, scores), tracks)
        # A second, detached span must establish its own identity.
        scores[:, :, 2] = 0
        scores[:, 80:84, 0] = 0
        np.testing.assert_array_equal(sc.reconcile(tracks, views, scores), tracks)
        # Unsupported speech shared by all histories is never cut by this rule.
        scores[:] = 0
        np.testing.assert_array_equal(sc.reconcile(tracks, views, scores), tracks)
        # Only a disputed, unsupported tail can be suppressed.
        longer = tracks.copy()
        longer[0, 40 * FRAME :] = 0.1
        out = sc.reconcile(longer, [longer, longer, tracks], scores)
        np.testing.assert_array_equal(out, tracks)

    def test_one_hop_cannot_fill_an_internal_pause_but_can_extend_the_ending(self):
        np = self.np
        full = np.zeros((2, 80 * FRAME), np.float32)
        full[0] = 0.1
        median = full.copy()
        for frame in (35, 52, 79):
            median[0, frame * FRAME : (frame + 1) * FRAME] = 0
        evidence = np.zeros((2, 160, 3))
        evidence[:, :, 0] = 1
        evidence[0, 2 * 35, 0] = 0
        evidence[1, -1, 0] = 0
        result = sc.reconcile(median, [full, median, median], evidence)
        expected = full.copy()
        expected[0, 35 * FRAME : 36 * FRAME] = 0
        expected[0, -sc.HOP :] = 0
        np.testing.assert_array_equal(result, expected)
        self.assertFalse(median[0, 52 * FRAME : 53 * FRAME].any())

    def test_moderate_unopposed_support_can_retain_but_never_restore_a_sentence(self):
        np = self.np
        t = np.zeros((2, 2 * RATE))
        t[0] = 0.15
        clipped = t.copy()
        clipped[0, :RATE] = 0
        scores = np.zeros((2, 200, 3))
        scores[:, :, 0] = 0.65
        views = [t, clipped, t]
        np.testing.assert_array_equal(sc.reconcile(t, views, scores), t)
        np.testing.assert_array_equal(
            sc.reconcile(clipped, [t, clipped, clipped], scores), clipped
        )
        for other in (1, 2):
            conflicting = scores.copy()
            conflicting[0, :100, other] = 0.3
            np.testing.assert_array_equal(sc.reconcile(t, views, conflicting), clipped)

    def test_missing_opener_stops_at_first_doubt_and_keeps_absolute_timing(self):
        np = self.np
        context = self.context([], [])
        audio = np.full(2 * RATE, 0.2, np.float32)
        tracks = np.zeros((2, len(audio)), np.float32)
        scores = np.zeros((2, 200, 3))
        scores[:, 5:, 1] = 0.99
        scores[1, 126:128, 2] = 0.3
        self.matcher.vector = lambda x: np.array([0.12, 0.54])
        result = context.opening(audio, tracks, scores)
        self.assertFalse(tracks.any())
        self.assertFalse(result[0].any())
        expected = np.zeros_like(audio)
        region = slice(5 * sc.HOP, 126 * sc.HOP)
        expected[region] = audio[region]
        np.testing.assert_array_equal(result[1], expected)
        tracks[0, 40 * FRAME] = 0.3
        self.assertIs(context.opening(audio, tracks, scores), tracks)

    def test_missing_opener_requires_continuity_slot_agreement_and_both_edges(self):
        np = self.np
        context = self.context([], [])
        audio = np.full(2 * RATE, 0.2, np.float32)
        tracks = np.zeros((2, len(audio)), np.float32)
        scores = np.zeros((2, 200, 3))
        scores[:, :, 0] = 0.95
        for outputs in ([0.49], [0.6, 0.39], [0.6, 0.5, 0.39], [0.55, 0.45, 0.44]):
            values = iter(outputs)
            self.matcher.vector = lambda x: np.array([next(values), 0.15])
            self.assertIs(context.opening(audio, tracks, scores), tracks)
        values = iter([0.55, 0.56, 0.44])
        self.assertTrue(context.opening(audio, tracks, scores)[0].any())
        self.matcher.vector = lambda x: np.array([0.67, 0.15])
        for other in (1, 2):
            overlap = scores.copy()
            overlap[1, 80:85, other] = 0.7
            self.assertIs(context.opening(audio, tracks, overlap), tracks)
        scores[0, :15, 0] = 0
        self.assertIs(context.opening(audio, tracks, scores), tracks)
        scores[0, :15, 0] = 0.95
        audio[20 * FRAME : 40 * FRAME] = 0
        self.assertIs(context.opening(audio, tracks, scores), tracks)

    def test_attenuated_opener_needs_independent_support_for_a_weak_ending(self):
        np = self.np
        context = self.context([], [])
        self.matcher.vector = lambda x: np.array([0.7, 0.1])
        x = np.full(2 * RATE, 0.2, np.float32)
        evidence = np.zeros((2, 200, 3))
        evidence[:, :120, 0] = 1
        evidence[:, 100:, 2] = 0.8
        projections = np.zeros((2, len(x)), np.float32)
        projections[0, :RATE] = 0.19
        projections[0, RATE : RATE + FRAME] = 0.06
        tail = np.zeros_like(projections)
        tail[0, RATE + FRAME :] = 0.01
        tracks = projections * 0.3
        calls = []

        def retry(short=False):
            calls.append(short)
            return projections, tail

        y = context.opening(x, tracks, evidence, retry)
        self.assertEqual(calls, [False, True])
        np.testing.assert_array_equal(y[0, :RATE], x[:RATE])
        np.testing.assert_allclose(y[0, RATE : RATE + FRAME], 0.06)
        np.testing.assert_allclose(y[0, RATE + FRAME : RATE + 3200], 0.01)
        self.assertFalse(y[:, RATE + 3200 :].any())
        self.assertFalse(y[1].any())
        unconfirmed = context.opening(
            x, tracks, evidence, lambda short=False: (projections, tail * (not short))
        )
        self.assertFalse(unconfirmed[:, RATE + FRAME :].any())
        # An intact opening or a registered interruption cannot trigger a retry.
        self.assertIs(context.opening(x, projections, evidence, self.fail), projections)
        evidence[:, :, 2] = 0
        evidence[:, 100:, 1] = 0.8
        self.assertIs(context.opening(x, tracks, evidence, self.fail), tracks)

    def test_weak_tail_requires_two_estimates_and_stops_at_change_of_speaker(self):
        np = self.np
        x = np.full(2 * RATE + 19, 0.2)
        t = np.stack((x.copy(), x * 0))
        t[0, RATE:] = 0
        p = np.zeros((2, (len(x) + sc.HOP - 1) // sc.HOP, 3))
        p[:, :, 0] = 1
        weak = np.stack((x * 0.1, x * 0))
        silent = np.zeros_like(weak)
        views = [t, t, t]

        def join(tails):
            return sc.reconcile(t, views, p, audio=x, tails=tails)

        np.testing.assert_array_equal(join([weak, silent, silent]), t)
        np.testing.assert_array_equal(join([weak, weak * 6, silent]), t)
        # An estimate that only occurred in the prefix cannot qualify.
        views[1] = silent
        np.testing.assert_array_equal(join([weak, weak, silent]), t)
        views[1] = t
        result = join([weak, weak, silent])
        np.testing.assert_array_equal(result[:, :RATE], t[:, :RATE])
        np.testing.assert_allclose(result[0, RATE : RATE + 4000], 0.02)
        self.assertFalse(result[:, RATE + 4000 :].any())
        p[1, 104, 0] = 0
        changed = join([weak, weak, weak])
        self.assertTrue(changed[0, RATE : RATE + 640].any())
        self.assertFalse(changed[:, RATE + 640 :].any())

    def test_only_two_quiet_high_frequency_estimates_can_dominate_a_tail(self):
        np = self.np
        x = np.full(RATE, 0.2)
        t = np.stack([x.copy(), x * 0])
        t[0, RATE // 2 :] = 0
        certain = np.ones(len(x), dtype=bool)

        def recover(strength, high=True, copies=2):
            tail = np.full_like(t, strength)
            tail[1] = 0
            if high:
                tail[0, 1::2] *= -1
            tails = [tail] * copies + [t * 0] * (3 - copies)
            result = t[0].copy()
            sc.weak_ending(t[0] + tail[0], 0, t[0], [t] * 3, tails, certain, result)
            return result[RATE // 2 :]

        self.assertTrue(recover(0.01).any())
        self.assertFalse(recover(0.01, copies=1).any())
        self.assertFalse(recover(0.01, high=False).any())
        self.assertFalse(recover(0.02).any())

    def test_partial_intrusion_evidence_can_filter_only_the_restored_tail(self):
        np = self.np
        audio = np.full(RATE, 0.2, np.float32)
        current = np.stack([audio * 0.5, audio * 0])
        before = current.copy()
        before[0, RATE // 2 :] = 0
        evidence = np.zeros((2, 100, 3))
        evidence[:, :, 0] = 0.95
        evidence[0, :, 2] = 0.43
        self.assertIs(sc.damp_intrusion(audio, current, evidence, before), current)
        evidence[1, :, 2] = 0.42
        self.assertIs(sc.damp_intrusion(audio, current, evidence), current)
        self.assertIs(sc.damp_intrusion(audio, current, evidence, current), current)
        self.assertIs(sc.damp_intrusion(audio, current, evidence, before * 0), current)
        evidence[0, 60:70, 1] = 0.36
        result = sc.damp_intrusion(audio, current, evidence, before)
        # Equal signal and residual amplitudes produce a 1 : 1.5² power ratio.
        expected = 0.2 / (1 + 1.5**2)
        np.testing.assert_allclose(
            result[0, 50 * sc.HOP : 60 * sc.HOP], expected, atol=1e-6
        )
        np.testing.assert_allclose(
            result[0, 70 * sc.HOP : 75 * sc.HOP], expected, atol=1e-6
        )
        np.testing.assert_array_equal(result[1], current[1])
        np.testing.assert_array_equal(result[:, : RATE // 2], current[:, : RATE // 2])
        np.testing.assert_array_equal(
            result[:, 60 * sc.HOP : 70 * sc.HOP], current[:, 60 * sc.HOP : 70 * sc.HOP]
        )
        np.testing.assert_array_equal(
            result[:, 75 * sc.HOP :], current[:, 75 * sc.HOP :]
        )

    def test_suppression_needs_both_orders_and_cannot_open_muted_samples(self):
        np = self.np
        x = np.full(RATE, 0.2, np.float32)
        y = np.stack([x * 0.5, x * 0])
        middle = slice(50 * sc.HOP, 55 * sc.HOP)
        y[0, middle] = 0
        evidence = np.zeros((2, 100, 3))
        evidence[:, :, 0] = 1
        evidence[0, 40:70, 2] = 0.9
        self.assertIs(sc.damp_intrusion(x, y, evidence), y)
        evidence[1, 40:70, 2] = 0.8
        both = np.stack([x * 0.5, x * 0.5])
        self.assertIs(sc.damp_intrusion(x, both, evidence), both)
        evidence[0, 60:65, 1] = 0.7
        original = y.copy()
        result = sc.damp_intrusion(x, y, evidence)
        np.testing.assert_array_equal(original, y)
        np.testing.assert_array_equal(result[:, : 34 * sc.HOP], y[:, : 34 * sc.HOP])
        np.testing.assert_array_equal(result[:, 70 * sc.HOP :], y[:, 70 * sc.HOP :])
        partner = slice(60 * sc.HOP, 65 * sc.HOP)
        np.testing.assert_array_equal(result[:, partner], y[:, partner])
        self.assertTrue((result[0, 42 * sc.HOP : 45 * sc.HOP] < 0.09).all())
        self.assertFalse(result[:, middle].any())
        self.assertFalse(result[1].any())

    def test_retry_changes_only_a_contiguous_verified_overlap(self):
        np = self.np
        context = self.context([], [])
        t = np.full((2, 2 * RATE), 0.1)
        t[1] = 0
        p = np.zeros((2, 200, 3))
        p[:, :, 0] = 1
        p[:, 50:150, 2] = 1
        self.matcher.vector = lambda x: np.array([0.6 if x.mean() > 0.15 else 0.4, 0.1])
        out = context.overlap(t, p, lambda: t * 2)
        np.testing.assert_array_equal(out[:, :8000], t[:, :8000])
        np.testing.assert_array_equal(out[:, 8000:24000], t[:, 8000:24000] * 2)
        np.testing.assert_array_equal(out[:, 24000:], t[:, 24000:])
        # A confident result, a registered partner and disjoint short
        # interruptions cannot trigger an additional separation.
        self.assertIs(context.overlap(out, p, self.fail), out)
        p[1, 50:150, 1] = 1
        self.assertIs(context.overlap(t, p, self.fail), t)
        p[:, :, 1] = 0
        p[:, 95:105, 2] = 0
        self.assertIs(context.overlap(t, p, self.fail), t)

    def test_retry_must_preserve_speech_and_verify_the_same_side(self):
        np = self.np
        context = self.context([], [])
        t = np.zeros((2, 2 * RATE))
        t[1] = 0.1
        p = np.zeros((2, 200, 3))
        p[:, :, 1:] = 1
        self.matcher.vector = lambda x: np.array([0.1, 0.6 if x.mean() > 0.15 else 0.4])
        shorter = t * 2
        shorter[1, RATE:] = 0
        self.assertIs(context.overlap(t, p, lambda: shorter), t)
        self.assertIs(context.overlap(t, p, lambda: t * 0), t)
        self.matcher.vector = lambda x: np.array([0.6 if x.mean() > 0.15 else 0.4, 0.1])
        self.assertIs(context.overlap(t, p, lambda: t * 2), t)
