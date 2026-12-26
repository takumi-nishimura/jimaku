"""Verify that the installed Cohere snapshot is checked before use."""

import hashlib
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import cohere_model


class CohereModelTests(unittest.TestCase):
    def test_nested_primary_weight_has_independent_digest_and_size(self):
        digest = hashlib.sha256(b"primary").hexdigest()
        spec = replace(
            cohere_model.NANO,
            primary="encoder/model.safetensors",
            weights_sha256=digest,
            files={"encoder/model.safetensors": 7, "stats": 1},
            additional_sha256={"stats": hashlib.sha256(b"a").hexdigest()},
        )
        with tempfile.TemporaryDirectory() as root:
            snapshot = Path(root) / spec.directory
            (snapshot / "encoder").mkdir(parents=True)
            (snapshot / spec.primary).write_bytes(b"primary")
            (snapshot / "stats").write_bytes(b"a")
            result = cohere_model.status(Path(root), spec, None)
            self.assertEqual((result["sha256"], result["weights_size"]), (digest, 7))
            self.assertIsNone(result["model_error"])
            (snapshot / "stats").write_bytes(b"b")
            self.assertIn(
                "mismatch for stats", cohere_model.verify(snapshot, spec)[1] or ""
            )

    def test_voice_tokenizer_digest_is_checked_even_if_size_matches(self):
        spec = replace(
            cohere_model.NANO,
            files={"model.safetensors": 1, "tokenizer": 1},
            weights_sha256=hashlib.sha256(b"a").hexdigest(),
            additional_sha256={"tokenizer": hashlib.sha256(b"b").hexdigest()},
        )
        with tempfile.TemporaryDirectory() as directory:
            snapshot = Path(directory)
            (snapshot / "model.safetensors").write_bytes(b"a")
            (snapshot / "tokenizer").write_bytes(b"a")
            self.assertIn(
                "SHA-256 mismatch for tokenizer",
                cohere_model.verify(snapshot, spec)[1] or "",
            )
            (snapshot / "tokenizer").write_bytes(b"b")
            self.assertIsNone(cohere_model.verify(snapshot, spec)[1])

    def test_incomplete_wrong_size_and_wrong_digest_are_distinct(self):
        weights = b"weights"
        expected = hashlib.sha256(weights).hexdigest()
        spec = replace(
            cohere_model.NANO,
            files={"model.safetensors": 7, "config.json": 2},
            weights_sha256=expected,
        )
        with tempfile.TemporaryDirectory() as directory:
            snapshot = Path(directory)
            path = snapshot / "model.safetensors"
            path.write_bytes(weights)
            self.assertIn("config.json", cohere_model.verify(snapshot, spec)[1] or "")
            (snapshot / "config.json").write_text("{}")
            path.write_bytes(b"wrong")
            self.assertIn("size", cohere_model.verify(snapshot, spec)[1] or "")
            path.write_bytes(b"corrupt")
            self.assertIn("SHA-256", cohere_model.verify(snapshot, spec)[1] or "")
            path.write_bytes(weights)
            self.assertEqual(cohere_model.verify(snapshot, spec), (expected, None))
