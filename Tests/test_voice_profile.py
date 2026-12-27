"""Exercise private voice enrolment without a microphone or model."""

import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import voice_profile as profile


class ProfileTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state = Path(folder.name)
        self.path = self.state / profile.PROFILE
        self.vector = [1.0] + [0.0] * 191

    def command(self, action, data=b""):
        replies = []
        profile.serve(action, self.state, io.BytesIO(data), replies.append)
        return replies

    def test_atomic_private_profile_does_not_overwrite_or_echo_voice(self):
        self.assertEqual(self.command("status"), ["absent"])
        profile.save_profile(self.state, self.vector)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(
            set(json.loads(self.path.read_text())), {"schema", "model", "embedding"}
        )
        self.assertEqual(self.command("status"), ["registered"])
        self.assertEqual(self.command("register"), ["exists"])
        with self.assertRaises(FileExistsError):
            profile.save_profile(self.state, self.vector[::-1])
        self.assertEqual(profile.load_profile(self.state), self.vector)
        self.assertEqual(self.command("forget"), ["absent"])
        self.assertEqual(list(self.state.iterdir()), [])

    def test_reject_unsafe_or_incompatible_profile(self):
        other = self.state / "other"
        other.write_bytes(b"untouched")
        self.path.symlink_to(other)
        with self.assertRaises(OSError):
            profile.load_profile(self.state)
        with self.assertRaises(ValueError):
            profile.forget(self.state)
        self.path.unlink()
        profile.save_profile(self.state, self.vector)
        os.chmod(self.path, 0o644)
        with self.assertRaises(ValueError):
            self.command("status")
        self.path.chmod(0o600)
        self.path.write_text('{"model": "old", "schema": 1}')
        with self.assertRaises(ValueError):
            self.command("status")
        profile.forget(self.state)
        self.assertEqual(other.read_bytes(), b"untouched")
        for bad in ([], [0] * 192, [float("nan")] * 192, [True] + [0] * 191):
            with self.assertRaises(ValueError):
                profile.save_profile(self.state, bad)
        self.assertFalse(self.path.exists())

    @unittest.skipUnless(
        importlib.util.find_spec("numpy"), "optional MLX runtime uses NumPy"
    )
    def test_only_complete_supported_spans_are_labeled(self):
        import numpy as np

        profile.save_profile(self.state, self.vector)

        def encode(audio):
            return self.vector if audio[0] > 0 else self.vector[::-1]

        one = np.tile(np.array([0.03, -0.03], dtype="<f4"), 8000)
        packets = [
            one,
            np.tile(one, 2),
            np.tile(-one, 2),
            np.concatenate((one, -one)),
            np.zeros_like(one),
        ]
        data = b"".join(struct.pack("<I", x.nbytes) + x.tobytes() for x in packets)
        with patch.object(profile, "load_encoder", return_value=encode):
            self.assertEqual(
                self.command("match", data),
                ["ready", "unknown", "self", "unknown", "unknown", "unknown"],
            )

    @unittest.skipUnless(
        importlib.util.find_spec("numpy"), "optional MLX runtime uses NumPy"
    )
    def test_live_guests_are_local_to_one_stream_and_disjoint_from_self(self):
        import numpy as np

        profile.save_profile(self.state, self.vector)
        before = self.path.read_bytes()

        def encode(audio):
            return np.eye(192, dtype=np.float32)[round(audio[0] * 100) - 1]

        def packet(number, *speakers):
            data = b"".join(
                np.tile(np.array([i, -i], dtype="<f4") / 100, 8000).tobytes()
                for i in speakers
            )
            return struct.pack("<BI", number, len(data)) + data

        with patch.object(profile, "load_encoder", return_value=encode):
            data = b"".join(
                [
                    packet(1, 1, 1),
                    packet(0, 2, 2, 2),
                    packet(2, 3, 3),
                    packet(2, 2, 2),
                    packet(0, 1, 1, 1),
                    packet(0, 2, 3, 2),
                    packet(1, 2, 3),
                    packet(1, 1),
                ]
            )
            self.assertEqual(
                self.command("live", data),
                ["ready", "self", "guest:1", "guest:2", "guest:1"] + ["unknown"] * 4,
            )
            self.assertEqual(
                self.command("live", packet(4, 2, 2)), ["ready", "guest:4"]
            )
            with patch.object(profile, "load_profile", side_effect=AssertionError):
                self.assertEqual(
                    self.command("live-anonymous", packet(3, 1, 1)),
                    ["ready", "guest:3"],
                )
            with self.assertRaises(ValueError):
                self.command("live", packet(9, 1, 1))
            with self.assertRaises(EOFError):
                self.command("live", packet(1, 1, 1)[:-1])
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(list(self.state.iterdir()), [self.path])

    def test_invalid_or_interrupted_frame_never_writes(self):
        with patch.object(profile, "load_encoder", return_value=None):
            self.assertEqual(self.command("register"), ["ready"])
            with self.assertRaises(EOFError):
                self.command("register", struct.pack("<I", 16) + b"1")
            for length in (1, 0, profile.MAX_BYTES + 4):
                with self.assertRaises(ValueError):
                    self.command("register", struct.pack("<I", length))
        self.assertFalse(self.path.exists())

    @unittest.skipUnless(
        importlib.util.find_spec("numpy"), "optional MLX runtime uses NumPy"
    )
    def test_enrollment_requires_consistent_halves_and_sufficient_active_speech(self):
        import numpy as np

        def encode(audio):
            return self.vector if audio[0] > 0 else self.vector[::-1]

        def run(audio):
            return self.command("register", struct.pack("<I", len(audio)) + audio)

        clip = np.tile(np.array([0.02, -0.02], dtype="<f4"), 12000)
        with patch.object(profile, "load_encoder", return_value=encode):
            for invalid in (
                bytes(4 * 48000),
                clip.tobytes(),
                clip.tobytes() + (-clip).tobytes(),
                (clip * 50).tobytes() * 2,
                (clip * np.nan).tobytes() * 2,
            ):
                self.assertEqual(run(invalid), ["ready", "unsuitable"])
                self.assertFalse(self.path.exists())
            self.assertEqual(run(clip.tobytes() * 2), ["ready", "registered"])
        self.assertEqual(profile.load_profile(self.state), self.vector)
