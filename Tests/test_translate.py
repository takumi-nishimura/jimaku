import importlib.util
import json
import os
import select
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any, cast
from unittest.mock import patch


MODULE_PATH = Path(__file__).resolve().parents[1] / "runtime" / "translate.py"
spec = importlib.util.spec_from_file_location("jimaku_translate", MODULE_PATH)
assert spec is not None
translate = cast(Any, importlib.util.module_from_spec(spec))
assert spec.loader is not None
spec.loader.exec_module(translate)


class CleanOutputTests(unittest.TestCase):
    def test_removes_special_markers(self):
        self.assertEqual(
            translate.clean_output("訳文<|plamo:eos|>ignored"),
            "訳文",
        )

    def test_partial_hides_incomplete_marker(self):
        self.assertEqual(translate.clean_output("訳文<|plamo:", partial=True), "訳文")

    def test_max_tokens_scales_with_source_length(self):
        self.assertEqual(translate.compute_max_tokens("abc"), 48)
        self.assertEqual(translate.compute_max_tokens("x" * 200), 220)


class CancellationRegistryTests(unittest.TestCase):
    def test_cancel_before_start_is_retained_until_begin(self):
        registry = translate.CancellationRegistry()
        registry.cancel(7)
        event = registry.begin(7)
        self.assertTrue(event.is_set())
        registry.finish(7)

    def test_cancel_while_active_sets_event(self):
        registry = translate.CancellationRegistry()
        event = registry.begin(3)
        registry.cancel(3)
        self.assertTrue(event.is_set())
        registry.finish(3)


class GenerationTests(unittest.TestCase):
    def test_stream_generation_stops_when_cancelled(self):
        cancel_event = threading.Event()

        def pieces():
            yield "first"
            cancel_event.set()
            yield "second"

        result, cancelled = translate.generate_translation(
            model=None,
            tokenizer=None,
            prompt="prompt",
            max_tokens=8,
            sampler=None,
            stream_generate=lambda *args, **kwargs: pieces(),
            generate=None,
            request_id=11,
            emit_partials=False,
            cancel_event=cancel_event,
        )

        self.assertTrue(cancelled)
        self.assertIsNone(result)

    def test_partials_are_limited_by_publish_interval(self):
        cancel_event = threading.Event()
        messages = []
        original_reply = translate.reply
        translate.reply = lambda **message: messages.append(message)
        try:
            with patch.object(
                translate.time, "monotonic", side_effect=[100.0, 100.01, 100.05]
            ):
                result, cancelled = translate.generate_translation(
                    model=None,
                    tokenizer=None,
                    prompt="prompt",
                    max_tokens=8,
                    sampler=None,
                    stream_generate=lambda *args, **kwargs: iter(["一", "二", "三"]),
                    generate=None,
                    request_id=12,
                    emit_partials=True,
                    cancel_event=cancel_event,
                )
        finally:
            translate.reply = original_reply

        partials = [message["partial"] for message in messages if "partial" in message]
        self.assertEqual(partials, ["一"])
        self.assertFalse(cancelled)
        self.assertEqual(result, "一二三")


class WorkerProtocolTests(unittest.TestCase):
    def read_json(self, process, timeout=2.0):
        ready, _, _ = select.select([process.stdout], [], [], timeout)
        if not ready:
            self.fail("Timed out waiting for the translation worker")
        line = process.stdout.readline()
        if not line:
            self.fail("The translation worker closed stdout")
        return json.loads(line)

    def test_cancel_message_interrupts_active_generation(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            package = Path(temp_dir) / "mlx_lm"
            package.mkdir()
            (package / "__init__.py").write_text(
                """import time

class Tokenizer:
    def apply_chat_template(self, *args, **kwargs):
        return 'prompt'

def load(*args, **kwargs):
    return object(), Tokenizer()

def stream_generate(*args, **kwargs):
    for _ in range(1000):
        time.sleep(0.005)
        yield 'x'

def generate(*args, **kwargs):
    return 'unused'
""",
                encoding="utf-8",
            )
            (package / "sample_utils.py").write_text(
                "def make_sampler(*args, **kwargs):\n    return None\n",
                encoding="utf-8",
            )

            env = os.environ.copy()
            env["PYTHONPATH"] = temp_dir + os.pathsep + env.get("PYTHONPATH", "")
            process = subprocess.Popen(
                [sys.executable, str(MODULE_PATH), str(Path(temp_dir) / "model")],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
            )
            assert process.stdin is not None
            assert process.stdout is not None
            assert process.stderr is not None
            try:
                self.assertEqual(self.read_json(process), {"ready": True})
                process.stdin.write(
                    json.dumps(
                        {
                            "requestId": 1,
                            "source": "cancel this request",
                            "stream": False,
                        }
                    )
                    + "\n"
                )
                process.stdin.flush()
                time.sleep(0.03)
                process.stdin.write(json.dumps({"cancel": True, "requestId": 1}) + "\n")
                process.stdin.flush()

                started = time.monotonic()
                response = self.read_json(process)
                self.assertLess(time.monotonic() - started, 1.0)
                self.assertEqual(response, {"cancelled": True, "requestId": 1})
            finally:
                try:
                    process.stdin.close()
                except BrokenPipeError:
                    pass
                if process.poll() is None:
                    try:
                        process.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        process.terminate()
                        process.wait(timeout=2)
                process.stdout.close()
                process.stderr.close()


if __name__ == "__main__":
    unittest.main()
