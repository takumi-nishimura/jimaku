import hashlib
import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from runtime import speech_runtime as speech


class SpeechSetupTests(unittest.TestCase):
    def test_missing_and_modified_models_fail_closed(self):
        with tempfile.TemporaryDirectory() as scratch:
            state = Path(scratch)
            self.assertFalse(speech.status(state)["runtime_ready"])
            root = state / "speech" / speech.VERSION
            root.mkdir(parents=True)
            for name in ("speech", speech.LIB, speech.WORKER):
                path = root / name
                path.write_bytes(b"file")
                path.chmod(0o755)
            model = speech.MODELS[0]
            pin = {"size": 3, "sha256": hashlib.sha256(b"abc").hexdigest()}
            (root / "catalog.json").write_text(json.dumps({model: pin}))
            path = root / f"{model}.gguf"
            path.write_bytes(b"abc")
            self.assertTrue(speech.status(state)["models"][model]["ready"])
            path.write_bytes(b"bad")
            self.assertFalse(speech.status(state)["models"][model]["ready"])
            path.write_bytes(b"ab")
            self.assertFalse(speech.status(state)["models"][model]["ready"])
            (root / "catalog.json").write_text("{")
            self.assertFalse(speech.status(state)["runtime_ready"])

    def test_setup_never_executes_an_unverified_download(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            cache = root / "cache"

            def fake_fetch(command, **kwargs):
                Path(command[-2]).write_bytes(b"unverified")

            with patch.object(speech.subprocess, "run", side_effect=fake_fetch):
                with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                    speech.install_sdk(cache, root)
            self.assertFalse((root / "speech").exists())
            self.assertFalse((cache / speech.ARCHIVE).exists())

    def test_verified_archive_extracts_only_named_sdk_files(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            path = root / speech.ARCHIVE
            with zipfile.ZipFile(path, "w") as archive:
                for name in ("speech", speech.LIB, "speech.h", "unexpected"):
                    archive.writestr(name, b"content")
            with patch.object(speech, "SHA256", speech.digest(path)):
                speech.install_sdk(root, root)
            self.assertEqual((root / "speech").read_bytes(), b"content")
            self.assertFalse((root / "unexpected").exists())
