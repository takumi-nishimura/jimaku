"""Check enrolment, assignment and replay without using a microphone or model."""

import importlib.util
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import separate, separation_model


class IsolationTests(unittest.TestCase):
    def test_model_hashes_cover_all_files(self):
        for spec in separation_model.SPECS:
            self.assertEqual(len(spec.revision), 40)
            self.assertNotIn(spec.primary, spec.additional_sha256)
            self.assertEqual(set(spec.files), {spec.primary, *spec.additional_sha256})
            self.assertTrue(
                all(
                    len(x) == 64
                    for x in [spec.weights_sha256, *spec.additional_sha256.values()]
                )
            )

    def test_abstain_on_unknown_ambiguous_short_and_invalid_scores(self):
        for scores in (
            (0.3, 0.2),
            (0.7, 0.6),
            (0, float("nan")),
            (float("inf"), 0.1),
            (0.8,),
        ):
            self.assertIsNone(separate.decide(scores, 60))
        self.assertIsNone(separate.decide((0.8, 0.1), 24))
        self.assertEqual(separate.decide((0.8, 0.1), 25), 0)
        self.assertEqual(separate.decide((0.1, 0.8), 25), 1)

    def test_region_boundaries_and_balanced_long_utterance_tail(self):
        self.assertEqual(list(separate.regions([])), [])
        self.assertEqual(list(separate.regions([False] * 50)), [])
        signal = [False] * 8 + [True] * 155 + [False] * 19 + [True] * 30
        self.assertEqual(
            list(separate.regions(signal)), [(8, 85), (85, 163), (182, 212)]
        )
        self.assertEqual(
            list(separate.regions([True] + [False] * 18 + [True])), [(0, 20)]
        )

    def test_reject_invalid_private_inputs(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "test.wav"

            def write(n=8000, channels=1, rate=16000):
                with wave.open(str(path), "wb") as wav:
                    wav.setparams((channels, 2, rate, 0, "NONE", ""))
                    wav.writeframes(bytes(n * channels * 2))

            for args in ((0,), (16001,), (8000, 2), (8000, 1, 8000)):
                write(*args)
                with self.assertRaises(ValueError):
                    separate.read_pcm(path, 1)
            write()
            symlink = path.with_suffix(".link")
            symlink.symlink_to(path)
            with self.assertRaises(OSError):
                separate.read_pcm(symlink, 1)
            self.assertEqual(len(separate.read_pcm(path, 1)), 16000)
            path.write_bytes(path.read_bytes()[:-2])
            with self.assertRaises(ValueError):
                separate.read_pcm(path, 1)


@unittest.skipUnless(
    importlib.util.find_spec("numpy"), "optional MLX runtime uses NumPy"
)
class ProjectionTests(unittest.TestCase):
    def setUp(self):
        import numpy as np

        self.np = np
        self.a = np.full(32000, 0.2, dtype=np.float32)
        self.b = -self.a
        self.match = separate.Matcher(self.encode, [self.a, self.b])

    def encode(self, audio):
        return self.np.array([1.0, 0.0] if audio.mean() > 0 else [0.0, 1.0])

    def test_profile_is_always_local_and_cannot_be_the_peer(self):
        local = self.match.references[0].tolist()
        matcher = separate.Matcher(self.encode, [self.b], local_profile=local)
        self.np.testing.assert_allclose(matcher.references, self.match.references)
        with self.assertRaises(ValueError):
            separate.Matcher(self.encode, [self.a], local_profile=local)

    def test_reject_silent_and_indistinguishable_references(self):
        for ref in (self.a, self.a * 0, self.b[:5000]):
            with self.assertRaises(ValueError):
                separate.Matcher(self.encode, [self.a, ref])

    def test_projection_preserves_odd_lengths_and_does_not_invent_speech(self):
        np = self.np
        x = np.random.default_rng(1).normal(0, 0.1, 16093)
        slots = np.stack([0.6 * x, 0.4 * x])
        y = separate.project(x, slots)
        self.assertEqual(y.shape, (2, len(x)))
        np.testing.assert_allclose(y.sum(axis=0), x, atol=1e-6)
        self.assertFalse(separate.project(np.zeros_like(x), slots).any())
        for invalid in (slots[:1], slots[:, :-1], slots * np.nan):
            with self.assertRaises(ValueError):
                separate.project(x, invalid)

    def test_a_slot_is_not_a_person_and_two_slots_need_not_mean_two_speakers(self):
        np = self.np
        silence = np.zeros(8200)
        mixture = np.concatenate((self.a, silence, self.b, silence))
        for slots in (np.stack([mixture, mixture * 0]), np.stack([mixture, mixture])):
            out, events = self.match.assign(mixture, slots)
            self.assertEqual({e["side"] for e in events}, {"local", "peer"})
            self.assertFalse(out[1, :32000].any())
            self.assertFalse(out[0, 32000:].any())
            self.assertFalse(out[:, mixture == 0].any())
            np.testing.assert_allclose(out.sum(axis=0), mixture, atol=1e-5)

    def test_only_rejected_audio_stays_silent_without_changing_time(self):
        np = self.np
        audio = self.a[:4321]
        out, events = self.match.assign(audio, np.stack([audio, audio]))
        self.assertEqual(out.shape, (2, 4321))
        self.assertFalse(out.any())
        self.assertTrue(events)
        self.assertTrue(all(event["side"] is None for event in events))

    def test_optional_tail_is_separate_bounded_and_follows_the_assigned_side(self):
        np = self.np
        # Below the raw estimate threshold but still present in the mixture.
        quiet = np.full(8000, 0.003, dtype=np.float32)
        mixture = np.concatenate((self.a, quiet))
        slots = np.stack((mixture * 0, mixture))
        expected, events = self.match.assign(mixture, slots)
        tails = np.zeros_like(slots)
        output, actual = self.match.assign(mixture, slots, tails=tails)
        np.testing.assert_array_equal(output, expected)
        self.assertEqual(actual, events)
        self.assertFalse(output[0, 32000:].any())
        self.assertFalse(tails[1].any())
        self.assertFalse(tails[0, :32000].any())
        self.assertTrue(tails[0, 32000:36000].any())
        self.assertFalse(tails[0, 36000:].any())

    def test_independent_matches_reuse_embeddings_without_changing_audio_or_events(
        self,
    ):
        np = self.np
        calls = []

        def encode(x):
            calls.append(len(x))
            return self.encode(x)

        match = separate.Matcher(encode, [self.a, self.b])
        mix = np.concatenate((self.a[:16_000], np.zeros(8_000), self.b[:9_600]))
        slots = np.stack((mix, np.zeros_like(mix)))
        calls.clear()
        before, events = match.assign(mix, slots)
        expected = calls.copy()
        calls.clear()
        seen = []
        after, actual = match.assign(
            mix, slots, on_match=lambda *args: seen.append(args)
        )
        self.assertEqual(calls, expected)
        self.assertEqual(events, actual)
        np.testing.assert_array_equal(before, after)
        self.assertEqual([s[:3] for s in seen], [(0, 16_000, 0), (24_000, 33_600, 1)])
        for _, _, side, projected, original in seen:
            np.testing.assert_array_equal(projected, match.references[side])
            np.testing.assert_array_equal(original, match.references[side])

    def test_unmasked_evidence_requires_small_residual_and_agreement(self):
        np = self.np

        def test(mask, projected, original):
            def encode(x):
                if len(x) >= 32000:
                    return np.array([*self.encode(x), 0.0])
                a, b = original if x.mean() >= 0.199 else projected
                return np.array([a, b, np.sqrt(1 - a * a - b * b)])

            match = separate.Matcher(encode, [self.a, self.b])
            clean = separate.blocks(self.a[:8640])
            active = np.ones(27, dtype=bool)
            return list(match.identify(clean * mask, active, 0, 27, original=clean))

        self.assertEqual(test(0.97, (0.49, 0.2), (0.51, 0.2)), [(0, 27, 0)])
        for mask, projected, original in (
            (0.9, (0.49, 0.2), (0.65, 0.2)),
            (0.97, (0.49, 0.2), (0.49, 0.1)),
            (0.97, (0.48, 0.46), (0.6, 0.2)),
            (0.97, (0.7, 0.2), (0.1, 0.7)),
        ):
            self.assertEqual(test(mask, projected, original), [(0, 27, None)])

    def test_conflicting_short_reply_cannot_inherit_the_longer_speakers_match(self):
        np = self.np
        for pause in (0, 3):
            signal = np.concatenate(
                (self.a, np.zeros(pause * separate.FRAME), self.b[:6400])
            )
            frames = separate.blocks(signal)
            active = separate.level(frames) > 0.002
            results = list(self.match.identify(frames, active, 0, len(frames)))
            if pause:
                self.assertEqual(results, [(0, 100, 0), (103, 123, None)])
            else:
                self.assertEqual(results, [(0, 120, None)])
            reverse = list(
                self.match.identify(frames[::-1], active[::-1], 0, len(frames))
            )
            if pause:
                self.assertEqual(reverse, [(0, 20, None), (23, 123, 0)])
            else:
                self.assertEqual(reverse, [(0, 120, None)])

    def test_private_output_never_reuses_an_existing_directory(self):
        with tempfile.TemporaryDirectory() as root:
            target = Path(root) / "output"
            separate.save(target, [self.a, self.b])
            self.assertEqual(target.stat().st_mode & 0o077, 0)
            with self.assertRaises(FileExistsError):
                separate.save(target, [self.b, self.a])
            self.assertEqual(
                separate.read_pcm(target / "local.wav", 2),
                separate.pcm16(self.a).tobytes(),
            )
            self.assertEqual(
                separate.read_pcm(target / "peer.wav", 2),
                separate.pcm16(self.b).tobytes(),
            )
