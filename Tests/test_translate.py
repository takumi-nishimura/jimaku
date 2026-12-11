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
from types import SimpleNamespace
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


GENERATED_TOKEN_BASE = 1_000_000


class FakeCacheLayer:
    def __init__(self):
        self.offset = 0
        self.tokens = []

    def add(self, token):
        self.tokens.append(token)
        self.offset += 1

    def is_trimmable(self):
        return True

    def trim(self, count):
        count = min(self.offset, count)
        if count:
            del self.tokens[len(self.tokens) - count :]
            self.offset -= count
        return count

    @property
    def nbytes(self):
        return len(self.tokens)


class CopyFailingCacheLayer(FakeCacheLayer):
    def __deepcopy__(self, memo):
        raise RuntimeError("copy failed")


class FakeTokenizer:
    bos_token = "<BOS>"

    def encode(self, text, add_special_tokens=False):
        tokens = [ord(character) for character in text]
        if add_special_tokens:
            return [1] + tokens
        return tokens

    def decode(self, tokens):
        return "".join(chr(token) for token in tokens if 0 <= token <= 0x10FFFF)

    def apply_chat_template(
        self,
        messages,
        source_lang=None,
        target_lang=None,
        add_generation_prompt=True,
        tokenize=False,
        **kwargs,
    ):
        context = kwargs.get("context", "")
        extras = "".join(
            f"|{name}:{kwargs[name]}" for name in sorted(kwargs) if name != "context"
        )
        return (
            f"{self.bos_token}|ctx:{context}|src:{source_lang}|dst:{target_lang}"
            f"{extras}|user:{messages[-1]['content']}|out:"
        )


class FakeStreamGenerate:
    def __init__(self, tokenizer, before_first_yield=None):
        self.tokenizer = tokenizer
        self.before_first_yield = before_first_yield
        self.calls = []

    def __call__(self, model, tokenizer, prompt, max_tokens, sampler, **kwargs):
        prompt = list(prompt)
        prompt_cache = kwargs.get("prompt_cache")
        self.calls.append({"prompt": prompt, "prompt_cache": prompt_cache})
        if prompt_cache is None:
            layer = FakeCacheLayer()
        else:
            layer = prompt_cache[0]

        def pieces():
            for token in prompt:
                layer.add(token)
            full_prompt = tokenizer.decode(layer.tokens)
            after_user = full_prompt.rsplit("|user:", 1)[-1]
            payload = after_user.rsplit("|out:", 1)[0]
            translated = "T:" + payload
            split = max(1, len(translated) // 2)
            output_pieces = (
                translated[:split],
                translated[split:] + "<|plamo:eos|>",
            )
            for index, piece in enumerate(output_pieces):
                layer.add(GENERATED_TOKEN_BASE + index)
                if index == 0 and self.before_first_yield is not None:
                    self.before_first_yield()
                yield SimpleNamespace(text=piece)

        return pieces()


class RaisingStreamGenerate:
    def __init__(self, base):
        self.base = base

    def __call__(self, *args, **kwargs):
        responses = self.base(*args, **kwargs)

        def pieces():
            for response in responses:
                yield response
                raise RuntimeError("generation failed")

        return pieces()


class PromptCacheTests(unittest.TestCase):
    def setUp(self):
        self.model = object()
        self.tokenizer = FakeTokenizer()

    def make_manager(self, layer_factory=FakeCacheLayer):
        return translate.PromptCacheManager(
            make_cache=lambda model: [layer_factory()],
            can_trim_cache=lambda cache: all(layer.is_trimmable() for layer in cache),
            trim_cache=lambda cache, count: cache[0].trim(count),
        )

    def run_cached(
        self,
        manager,
        source,
        stream_generate,
        *,
        context="context",
        source_lang="en",
        target_lang="ja",
        template_options=None,
        cancel_event=None,
        emit_partials=False,
        model=None,
        model_identity="fake-model",
        tokenizer=None,
    ):
        model = self.model if model is None else model
        tokenizer = self.tokenizer if tokenizer is None else tokenizer
        options = {"context": context} if context else {}
        if template_options:
            options.update(template_options)
        prepared = translate.prepare_translation_prompt(
            model_identity=model_identity,
            model=model,
            tokenizer=tokenizer,
            source=source,
            source_lang=source_lang,
            target_lang=target_lang,
            template_options=options,
            cache_manager=manager,
        )
        result, cancelled = translate.generate_translation(
            model=model,
            tokenizer=tokenizer,
            prompt=prepared.suffix_tokens,
            max_tokens=16,
            sampler=None,
            stream_generate=stream_generate,
            generate=None,
            request_id=21,
            emit_partials=emit_partials,
            cancel_event=cancel_event or threading.Event(),
            prompt_cache=prepared.prompt_cache,
            cache_finalizer=lambda status: manager.finish(prepared, status),
        )
        return result, cancelled, prepared

    def test_compatible_repeated_prompt_reuses_all_but_final_prompt_token(self):
        manager = self.make_manager()
        stream_generate = FakeStreamGenerate(self.tokenizer)

        self.run_cached(manager, "hello", stream_generate)
        result, cancelled, prepared = self.run_cached(manager, "hello", stream_generate)

        self.assertFalse(cancelled)
        self.assertEqual(result, "T:hello")
        self.assertEqual(prepared.reused_tokens, len(prepared.tokens) - 1)
        self.assertEqual(len(prepared.suffix_tokens), 1)
        self.assertEqual(manager.stats["hits"], 1)

    def test_incompatible_prompt_inputs_never_reuse(self):
        cases = (
            ("context", {"context": "other context"}),
            ("source language", {"source_lang": "ja"}),
            ("target language", {"target_lang": "en"}),
            ("template option", {"template_options": {"form": "plain"}}),
            ("model identity", {"model_identity": "other-model"}),
            ("model object", {"model": object()}),
            ("tokenizer", {"tokenizer": FakeTokenizer()}),
        )
        for name, overrides in cases:
            with self.subTest(name):
                manager = self.make_manager()
                stream_generate = FakeStreamGenerate(self.tokenizer)
                self.run_cached(manager, "hello", stream_generate)
                kwargs = {
                    "context": "context",
                    "source_lang": "en",
                    "target_lang": "ja",
                }
                kwargs.update(overrides)
                _, _, prepared = self.run_cached(
                    manager,
                    "hello",
                    stream_generate,
                    **kwargs,
                )

                self.assertEqual(prepared.reused_tokens, 0)
                self.assertEqual(manager.stats["hits"], 0)

    def test_cancellation_does_not_poison_later_translations(self):
        manager = self.make_manager()
        cancel_event = threading.Event()
        cancelling_stream = FakeStreamGenerate(
            self.tokenizer,
            before_first_yield=cancel_event.set,
        )

        _, cancelled, _ = self.run_cached(
            manager,
            "hello",
            cancelling_stream,
            cancel_event=cancel_event,
        )

        self.assertTrue(cancelled)
        entry = manager._entry
        self.assertIsNotNone(entry)
        self.assertEqual(list(entry.tokens), entry.cache[0].tokens)
        self.assertTrue(
            all(token < GENERATED_TOKEN_BASE for token in entry.cache[0].tokens)
        )

        stream_generate = FakeStreamGenerate(self.tokenizer)
        result, next_cancelled, prepared = self.run_cached(
            manager,
            "hello",
            stream_generate,
        )

        self.assertFalse(next_cancelled)
        self.assertEqual(result, "T:hello")
        self.assertGreater(prepared.reused_tokens, 0)

    def test_cached_streaming_partials_and_marker_stripping_are_unchanged(self):
        manager = self.make_manager()
        stream_generate = FakeStreamGenerate(self.tokenizer)
        messages = []
        original_reply = translate.reply
        translate.reply = lambda **message: messages.append(message)
        try:
            with patch.object(translate.time, "monotonic", side_effect=[100.0, 100.01]):
                result, cancelled, _ = self.run_cached(
                    manager,
                    "hello",
                    stream_generate,
                    emit_partials=True,
                )
        finally:
            translate.reply = original_reply

        partials = [message["partial"] for message in messages if "partial" in message]
        self.assertEqual(partials, ["T:h"])
        self.assertFalse(cancelled)
        self.assertEqual(result, "T:hello")

    def test_shorter_diverging_prompt_trims_to_longest_exact_prefix(self):
        manager = self.make_manager()
        stream_generate = FakeStreamGenerate(self.tokenizer)

        _, _, first = self.run_cached(manager, "hello world", stream_generate)
        result, cancelled, second = self.run_cached(manager, "hello", stream_generate)

        def common_prefix_length(left, right):
            count = 0
            for left_token, right_token in zip(left, right):
                if left_token != right_token:
                    break
                count += 1
            return count

        expected_common = min(
            common_prefix_length(first.tokens, second.tokens),
            len(second.tokens) - 1,
        )
        self.assertFalse(cancelled)
        self.assertEqual(result, "T:hello")
        self.assertGreater(expected_common, 0)
        self.assertLess(expected_common, len(first.tokens) - 1)
        self.assertEqual(second.reused_tokens, expected_common)
        self.assertEqual(manager.stats["hits"], 1)

    def test_growing_draft_processes_only_new_prompt_tokens(self):
        manager = self.make_manager()
        stream_generate = FakeStreamGenerate(self.tokenizer)
        base_source = "alpha " * 60
        grown_source = base_source + "beta gamma"

        _, _, first = self.run_cached(manager, base_source, stream_generate)
        _, _, second = self.run_cached(manager, grown_source, stream_generate)

        def common_prefix_length(left, right):
            count = 0
            for left_token, right_token in zip(left, right):
                if left_token != right_token:
                    break
                count += 1
            return count

        expected_common = min(
            common_prefix_length(first.tokens, second.tokens),
            len(second.tokens) - 1,
        )
        self.assertEqual(second.reused_tokens, expected_common)
        self.assertEqual(
            len(second.suffix_tokens),
            len(second.tokens) - expected_common,
        )
        self.assertLess(len(second.suffix_tokens), len(second.tokens) // 2)
        self.assertEqual(
            manager.stats["processed_prompt_tokens"],
            len(first.tokens) + len(second.suffix_tokens),
        )
        self.assertEqual(manager.stats["reused_prompt_tokens"], second.reused_tokens)

    def test_generation_error_discards_candidate_and_preserves_prior_cache(self):
        manager = self.make_manager()
        stream_generate = FakeStreamGenerate(self.tokenizer)
        self.run_cached(manager, "hello", stream_generate)
        raising_stream = RaisingStreamGenerate(FakeStreamGenerate(self.tokenizer))

        with self.assertRaisesRegex(RuntimeError, "generation failed"):
            self.run_cached(manager, "hello", raising_stream)

        self.assertGreaterEqual(manager.stats["discards"], 1)
        result, cancelled, prepared = self.run_cached(
            manager,
            "hello",
            FakeStreamGenerate(self.tokenizer),
        )
        self.assertFalse(cancelled)
        self.assertEqual(result, "T:hello")
        self.assertEqual(prepared.reused_tokens, len(prepared.tokens) - 1)

    def test_cache_copy_failure_falls_back_without_reuse(self):
        manager = self.make_manager(layer_factory=CopyFailingCacheLayer)
        stream_generate = FakeStreamGenerate(self.tokenizer)

        self.run_cached(manager, "hello", stream_generate)
        result, cancelled, prepared = self.run_cached(manager, "hello", stream_generate)

        self.assertFalse(cancelled)
        self.assertEqual(result, "T:hello")
        self.assertEqual(prepared.reused_tokens, 0)
        self.assertGreaterEqual(manager.stats["fallbacks"], 1)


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

    def encode(self, prompt, add_special_tokens=True):
        return list(range(len(prompt)))

def load(*args, **kwargs):
    return object(), Tokenizer()

def stream_generate(*args, **kwargs):
    prompt_cache = kwargs.get('prompt_cache')
    if prompt_cache is None:
        raise RuntimeError('prompt cache missing')
    prompt_cache[0].offset += len(kwargs['prompt'])
    for _ in range(1000):
        time.sleep(0.005)
        prompt_cache[0].offset += 1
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
            models = package / "models"
            models.mkdir()
            (models / "__init__.py").write_text("", encoding="utf-8")
            (models / "cache.py").write_text(
                """class PromptCacheLayer:
    def __init__(self):
        self.offset = 0

    def trim(self, count):
        self.offset -= count
        return count

def make_prompt_cache(model):
    return [PromptCacheLayer()]

def can_trim_prompt_cache(cache):
    return True

def trim_prompt_cache(cache, count):
    return cache[0].trim(count)
""",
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
