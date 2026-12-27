"""Check the isolated Japanese reply comparison without loading a model."""

import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchmarks import reply_recognition as replies
from benchmarks.isolation_asr import NANO
from runtime.separate import FRAME


@unittest.skipUnless(importlib.util.find_spec("numpy"), "needs numpy")
class ReplyRecognitionTests(unittest.TestCase):
    def test_clip_uses_measured_quiet_and_zero_fills_only_the_missing_margin(self):
        import numpy as np

        raw = np.repeat([0.002, *([0.05] * 6), -0.002], FRAME)
        actual = replies.window(raw)
        self.assertEqual(len(actual), 3200 + 6 * FRAME + 5600)
        self.assertEqual(actual[0], 0)
        self.assertGreater(actual[3199], 0)
        self.assertAlmostEqual(actual[3200], 0.025, places=4)
        self.assertLess(actual[3200 + 6 * FRAME], 0)
        self.assertEqual(actual[-1], 0)
        for x in (np.zeros(FRAME), np.ones(5 * FRAME), np.ones(76 * FRAME)):
            with self.assertRaises(ValueError):
                replies.window(x)

    def test_paired_gain_and_loss_use_the_same_windows_in_the_same_order(self):
        import numpy as np

        samples = [np.full(10, i, dtype=np.float32) for i in range(3)]
        records = list(zip(["はい", "そう", "いいえ"], samples, strict=True))
        with patch.object(
            replies,
            "recognize",
            side_effect=[["はい！", "", "いいえ"], ["", "そう", "いいえ"]],
        ) as recognize:
            first, second = replies.compare(Path("."), records, [NANO, "kanaria-v1.0"])
        self.assertEqual(first["matched"], 2)
        self.assertEqual(first["empty"], 1)
        self.assertEqual(second["matched"], 2)
        self.assertEqual(second["gained"], 1)
        self.assertEqual(second["lost"], 1)
        self.assertEqual(first["audioSHA256"], second["audioSHA256"])
        for call in recognize.call_args_list:
            self.assertEqual(call.args[2], "ja")
            for expected, actual in zip(samples, call.args[3], strict=True):
                np.testing.assert_array_equal(expected, actual)

    def test_both_cohere_models_request_verbatim_decoding(self):
        import numpy as np
        from benchmarks.isolation_asr import recognize

        for model in (NANO, "cohere-transcribe-2.0", "kanaria-v1.0"):
            with (
                patch("benchmarks.isolation_asr.subprocess.run") as run,
                patch("benchmarks.isolation_asr.responses", return_value=[""]),
            ):
                recognize(Path("."), model, "ja", [np.zeros(FRAME)])
            flags = run.call_args.args[0]
            self.assertEqual("verbatim" in flags, model.startswith("cohere-"))
