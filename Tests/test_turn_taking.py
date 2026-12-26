"""Validate duplex framing and causal scheduling without installed models."""

import io
import sys
import tempfile
import unittest
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import turn_taking as turns


class TurnTests(unittest.TestCase):
    def write(self, path, data, rate=turns.RATE):
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, rate, 0, "NONE", ""))
            wav.writeframes(data)

    def test_raw_and_two_wav_paths_agree_and_only_complete_frames_count(self):
        with tempfile.TemporaryDirectory() as name:
            a, b = Path(name) / "a.wav", Path(name) / "b.wav"
            left, right = b"\x01\xff", b"\xfe\x02"
            length = turns.FRAME * 3 + 1
            self.write(a, left * length)
            self.write(b, right * length)
            result = list(turns.wav_frames(a, b))
            self.assertEqual(result, [(left + right) * turns.FRAME] * 3)
            self.assertEqual(
                result, list(turns.pipe_frames(io.BytesIO((left + right) * length)))
            )
            with self.assertRaises(ValueError):
                list(turns.wav_frames(a, a))
            self.write(b, right * (length - 1))
            with self.assertRaises(ValueError):
                list(turns.wav_frames(a, b))
            self.write(b, right * length, rate=48000)
            with self.assertRaises(ValueError):
                list(turns.wav_frames(a, b))
            with self.assertRaises(ValueError):
                list(turns.pipe_frames(io.BytesIO(bytes(turns.FRAME_BYTES + 2))))

    def message(self, index, **fields):
        frame = dict(
            time_sec=0.08 * (index + 1),
            vad=[0.1, 0.1],
            p_bins_now=[0.01, 0.02],
            p_bins_future=[0.01, 0.02],
            p_bins=[[0.1] * 4, [0.1] * 4],
            p_now=[0.97, 0.03],
            p_future=[0.95, 0.05],
        )
        return dict(
            type="prediction", id=turns.ID, seq=index, frame={**frame, **fields}
        )

    def test_relative_scores_do_not_hold_quiet_channels(self):
        timing = turns.Timing()
        for i in range(3):
            out = timing.update(self.message(i), i)
            self.assertEqual(out["waitFor"], [i < 2, i < 2])
        busy = self.message(3, vad=[0.8, 0.1], p_bins_now=[0.2, 0.7])
        self.assertEqual(timing.update(busy, 3)["waitFor"], [True, True])
        for i in range(4, 7):
            out = timing.update(self.message(i, vad=[0.1, 0.7]), i)
            self.assertEqual(out["waitFor"], [i < 6, True])

    def test_invalid_worker_data_never_releases_a_channel(self):
        for bad in (
            self.message(1),
            self.message(0, time_sec=0.16),
            self.message(0, vad=[0.0]),
            self.message(0, vad=[1.1, 0.5]),
            self.message(0, p_bins_now=[float("nan"), 0.1]),
            self.message(0, p_bins=[[0.0], [0.0]]),
            {**self.message(0), "id": "other"},
        ):
            with self.assertRaises(ValueError):
                turns.Timing().update(bad, 0)
