"""Run the PFN MLX translation model for one jimaku session."""

import contextlib
import copy
import json
import queue
import signal
import sys
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

OUT = sys.stdout
MARKERS = ("<|plamo:tag|>", "<|plamo:bos|>", "<|plamo:eos|>")
PARTIAL_INTERVAL_SECONDS = 0.12


def reply(**message):
    OUT.write(json.dumps(message, ensure_ascii=False) + "\n")
    OUT.flush()


def reply_to(request_id, **message):
    if request_id is not None:
        message["requestId"] = request_id
    reply(**message)


class CancellationRegistry:
    def __init__(self):
        self._lock = threading.Lock()
        self._active = {}
        self._cancelled_before_start = set()

    def begin(self, request_id):
        if request_id is None:
            return threading.Event()
        event = threading.Event()
        with self._lock:
            if request_id in self._cancelled_before_start:
                event.set()
                self._cancelled_before_start.remove(request_id)
            self._active[request_id] = event
        return event

    def cancel(self, request_id):
        if request_id is None:
            return
        with self._lock:
            event = self._active.get(request_id)
            if event is not None:
                event.set()
            else:
                self._cancelled_before_start.add(request_id)

    def finish(self, request_id):
        if request_id is None:
            return
        with self._lock:
            self._active.pop(request_id, None)
            self._cancelled_before_start.discard(request_id)


def read_requests(requests, cancellations):
    for line in sys.stdin:
        try:
            request = json.loads(line)
        except json.JSONDecodeError as exc:
            requests.put({"protocolError": f"翻訳要求のJSONを読めなかった．{exc}"})
            continue
        if request.get("cancel") is True:
            cancellations.cancel(request.get("requestId"))
        else:
            requests.put(request)
    requests.put(None)


def clean_output(text: str, *, partial: bool = False) -> str:
    for marker in MARKERS:
        text = text.split(marker, 1)[0]
    if partial:
        idx = text.rfind("<|")
        if idx != -1 and any(marker.startswith(text[idx:]) for marker in MARKERS):
            text = text[:idx]
    return text.strip()


def compute_max_tokens(source: str) -> int:
    return min(220, max(48, len(source) * 2 + 24))


def tokenize_prompt(tokenizer, prompt):
    bos_token = getattr(tokenizer, "bos_token", None)
    add_special_tokens = bos_token is None or not prompt.startswith(bos_token)
    tokens = tokenizer.encode(prompt, add_special_tokens=add_special_tokens)
    return list(tokens), add_special_tokens


def _canonical_json(value):
    try:
        return json.dumps(
            value,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=True,
            default=repr,
        )
    except (TypeError, ValueError):
        return repr(value)


def _type_name(value):
    value_type = type(value)
    return f"{value_type.__module__}.{value_type.__qualname__}"


def _safe_getattr(value, name):
    try:
        return getattr(value, name, None)
    except Exception:
        return None


def make_prompt_cache_key(
    model_identity,
    model,
    tokenizer,
    source_lang,
    target_lang,
    template_options,
    add_special_tokens,
):
    return (
        str(model_identity),
        _type_name(model),
        id(model),
        _type_name(tokenizer),
        id(tokenizer),
        repr(_safe_getattr(tokenizer, "bos_token")),
        repr(_safe_getattr(tokenizer, "eos_token")),
        repr(_safe_getattr(tokenizer, "eos_token_id")),
        source_lang,
        target_lang,
        _canonical_json(template_options),
        bool(add_special_tokens),
        "apply_chat_template:add_generation_prompt:tokenize=False:v1",
    )


def longest_common_prefix_length(left, right):
    count = 0
    for left_token, right_token in zip(left, right):
        if left_token != right_token:
            break
        count += 1
    return count


def _single_cache_token_count(cache):
    offset = getattr(cache, "offset", None)
    if type(offset) is int:
        return offset
    nested = getattr(cache, "caches", None)
    if nested:
        counts = [_single_cache_token_count(item) for item in nested]
        if counts and all(count == counts[0] for count in counts):
            return counts[0]
    return None


def cache_token_count(cache):
    if not cache:
        return 0
    counts = [_single_cache_token_count(item) for item in cache]
    if all(count is not None and count == counts[0] for count in counts):
        return counts[0]
    return None


@dataclass
class PreparedPrompt:
    key: object
    tokens: tuple
    suffix_tokens: list
    reused_tokens: int
    prompt_cache: object


@dataclass
class _PromptCacheEntry:
    key: object
    tokens: tuple
    cache: object


class PromptCacheManager:
    def __init__(
        self,
        make_cache: Callable[..., Any] | None = None,
        can_trim_cache: Callable[..., Any] | None = None,
        trim_cache: Callable[..., Any] | None = None,
        copier=None,
    ):
        self._make_cache = make_cache
        self._can_trim_cache = can_trim_cache
        self._trim_cache = trim_cache
        self._copier = copy.deepcopy if copier is None else copier
        self._entry = None
        self.stats = {
            "requests": 0,
            "hits": 0,
            "misses": 0,
            "prompt_tokens": 0,
            "reused_prompt_tokens": 0,
            "processed_prompt_tokens": 0,
            "commits": 0,
            "discards": 0,
            "fallbacks": 0,
        }

    @property
    def enabled(self):
        return all(
            callable(operation)
            for operation in (
                self._make_cache,
                self._can_trim_cache,
                self._trim_cache,
            )
        )

    def _fresh_cache(self, model):
        make_cache = self._make_cache
        if make_cache is None:
            self.stats["fallbacks"] += 1
            return None
        try:
            return make_cache(model)
        except Exception:
            self.stats["fallbacks"] += 1
            return None

    def _copy_reusable_cache(self, entry, reuse_length):
        can_trim_cache = self._can_trim_cache
        trim_cache = self._trim_cache
        if can_trim_cache is None or trim_cache is None:
            raise ValueError("cache trim operations are unavailable")
        candidate = self._copier(entry.cache)
        trim_count = len(entry.tokens) - reuse_length
        if trim_count:
            if not can_trim_cache(candidate):
                raise ValueError("cached prompt state is not trimmable")
            trimmed = trim_cache(candidate, trim_count)
            if trimmed != trim_count:
                raise ValueError("cached prompt state trimmed incompletely")
        if cache_token_count(candidate) != reuse_length:
            raise ValueError("cached prompt state length is inconsistent")
        return candidate

    def prepare(self, key, model, tokens):
        tokens = tuple(tokens)
        reused_tokens = 0
        prompt_cache = None
        self.stats["requests"] += 1
        self.stats["prompt_tokens"] += len(tokens)

        if self.enabled and len(tokens) > 1:
            entry = self._entry
            if entry is not None and entry.key == key:
                common = longest_common_prefix_length(entry.tokens, tokens)
                reuse_length = min(common, len(entry.tokens), len(tokens) - 1)
                if reuse_length:
                    try:
                        prompt_cache = self._copy_reusable_cache(entry, reuse_length)
                        reused_tokens = reuse_length
                    except Exception:
                        self.stats["fallbacks"] += 1
                        prompt_cache = None
                        reused_tokens = 0
            if prompt_cache is None:
                prompt_cache = self._fresh_cache(model)

        suffix_tokens = list(tokens[reused_tokens:])
        self.stats["processed_prompt_tokens"] += len(suffix_tokens)
        if reused_tokens:
            self.stats["hits"] += 1
            self.stats["reused_prompt_tokens"] += reused_tokens
        else:
            self.stats["misses"] += 1
        return PreparedPrompt(
            key=key,
            tokens=tokens,
            suffix_tokens=suffix_tokens,
            reused_tokens=reused_tokens,
            prompt_cache=prompt_cache,
        )

    def finish(self, prepared, status):
        if prepared.prompt_cache is None:
            return
        if status not in {"completed", "cancelled"}:
            self.stats["discards"] += 1
            return
        try:
            target_tokens = tuple(prepared.tokens[:-1])
            if not target_tokens:
                raise ValueError("the prompt has no reusable prefix")
            token_count = cache_token_count(prepared.prompt_cache)
            if token_count is None:
                raise ValueError("cache token count is unavailable")
            trim_count = token_count - len(target_tokens)
            if trim_count < 0:
                raise ValueError("cache does not contain the whole prompt")
            if trim_count:
                can_trim_cache = self._can_trim_cache
                trim_cache = self._trim_cache
                if can_trim_cache is None or trim_cache is None:
                    raise ValueError("cache trim operations are unavailable")
                if not can_trim_cache(prepared.prompt_cache):
                    raise ValueError("generated cache state is not trimmable")
                trimmed = trim_cache(prepared.prompt_cache, trim_count)
                if trimmed != trim_count:
                    raise ValueError("generated cache state trimmed incompletely")
            if cache_token_count(prepared.prompt_cache) != len(target_tokens):
                raise ValueError("trimmed cache state length is inconsistent")
            self._entry = _PromptCacheEntry(
                key=prepared.key,
                tokens=target_tokens,
                cache=prepared.prompt_cache,
            )
            self.stats["commits"] += 1
        except Exception:
            self.stats["discards"] += 1


def prepare_translation_prompt(
    model_identity,
    model,
    tokenizer,
    source,
    source_lang,
    target_lang,
    template_options,
    cache_manager,
):
    template_options = dict(template_options or {})
    prompt = tokenizer.apply_chat_template(
        [{"role": "user", "content": source}],
        source_lang=source_lang,
        target_lang=target_lang,
        add_generation_prompt=True,
        tokenize=False,
        **template_options,
    )
    tokens, add_special_tokens = tokenize_prompt(tokenizer, prompt)
    key = make_prompt_cache_key(
        model_identity,
        model,
        tokenizer,
        source_lang,
        target_lang,
        template_options,
        add_special_tokens,
    )
    return cache_manager.prepare(key, model, tokens)


def generate_translation(
    model,
    tokenizer,
    prompt,
    max_tokens,
    sampler,
    stream_generate,
    generate,
    request_id,
    emit_partials,
    cancel_event,
    prompt_cache=None,
    cache_finalizer=None,
):
    cache_status = "error"
    generation_kwargs = {
        "prompt": prompt,
        "max_tokens": max_tokens,
        "sampler": sampler,
    }
    if prompt_cache is not None:
        generation_kwargs["prompt_cache"] = prompt_cache
    try:
        if stream_generate is not None:
            raw = ""
            last_partial = ""
            last_emit = 0.0
            responses = stream_generate(
                model,
                tokenizer,
                **generation_kwargs,
            )
            try:
                for response in responses:
                    if cancel_event.is_set():
                        cache_status = "cancelled"
                        return None, True
                    piece = (
                        response
                        if isinstance(response, str)
                        else getattr(response, "text", "")
                    )
                    if not piece:
                        continue
                    raw += piece
                    hit_marker = any(marker in raw for marker in MARKERS)
                    cleaned = clean_output(raw, partial=not hit_marker)
                    now = time.monotonic()
                    if (
                        emit_partials
                        and cleaned
                        and cleaned != last_partial
                        and (now - last_emit) >= PARTIAL_INTERVAL_SECONDS
                    ):
                        reply_to(request_id, partial=cleaned)
                        last_partial = cleaned
                        last_emit = now
                    if cancel_event.is_set():
                        cache_status = "cancelled"
                        return None, True
                    if hit_marker:
                        break
                if cancel_event.is_set():
                    cache_status = "cancelled"
                    return None, True
                cache_status = "completed"
                return clean_output(raw, partial=False), False
            finally:
                close = getattr(responses, "close", None)
                if close is not None:
                    close()

        translated = clean_output(
            generate(
                model,
                tokenizer,
                **generation_kwargs,
            ),
            partial=False,
        )
        if cancel_event.is_set():
            cache_status = "cancelled"
            return None, True
        cache_status = "completed"
        return translated, False
    finally:
        if cache_finalizer is not None:
            try:
                cache_finalizer(cache_status)
            except Exception:
                pass


def main():
    model_dir, *languages = sys.argv[1:]
    default_source_lang, default_target_lang = languages if languages else (None, None)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        with contextlib.redirect_stdout(sys.stderr):
            import mlx_lm
            from mlx_lm import generate, load
            from mlx_lm.sample_utils import make_sampler

            can_trim_prompt_cache_impl: Callable[..., Any] | None = None
            make_prompt_cache_impl: Callable[..., Any] | None = None
            trim_prompt_cache_impl: Callable[..., Any] | None = None
            try:
                from mlx_lm.models.cache import (
                    can_trim_prompt_cache as can_trim_prompt_cache_impl,
                    make_prompt_cache as make_prompt_cache_impl,
                    trim_prompt_cache as trim_prompt_cache_impl,
                )
            except Exception:
                pass

            stream_generate = getattr(mlx_lm, "stream_generate", None)
            loaded = load(
                model_dir,
                trust_remote_code=True,
                tokenizer_config={"trust_remote_code": True},
            )
            model, tokenizer = loaded[:2]
            sampler = make_sampler(temp=0)
            prompt_cache_manager = PromptCacheManager(
                make_cache=make_prompt_cache_impl,
                can_trim_cache=can_trim_prompt_cache_impl,
                trim_cache=trim_prompt_cache_impl,
            )
    except Exception as exc:
        reply(error=f"PLaMo の読み込みに失敗した．{exc}")
        return 1

    requests = queue.Queue()
    cancellations = CancellationRegistry()
    threading.Thread(
        target=read_requests,
        args=(requests, cancellations),
        daemon=True,
    ).start()

    reply(ready=True)
    while True:
        request = requests.get()
        if request is None:
            return 0
        if "protocolError" in request:
            reply(error=request["protocolError"])
            return 1

        request_id = request.get("requestId")
        cancel_event = cancellations.begin(request_id)
        try:
            source = request["source"]
            source_lang = request.get("sourceLanguage", default_source_lang)
            target_lang = request.get("targetLanguage", default_target_lang)
            context = request.get("context") or ""
            emit_partials = bool(request.get("stream", False))
            options = {"context": context} if context else {}
            max_tokens = compute_max_tokens(source)
            if cancel_event.is_set():
                reply_to(request_id, cancelled=True)
                continue
            with contextlib.redirect_stdout(sys.stderr):
                prompt_cache = None
                cache_finalizer = None
                if prompt_cache_manager.enabled:
                    prepared = prepare_translation_prompt(
                        model_identity=model_dir,
                        model=model,
                        tokenizer=tokenizer,
                        source=source,
                        source_lang=source_lang,
                        target_lang=target_lang,
                        template_options=options,
                        cache_manager=prompt_cache_manager,
                    )
                    prompt = prepared.suffix_tokens
                    prompt_cache = prepared.prompt_cache

                    def cache_finalizer(status, prepared=prepared):
                        prompt_cache_manager.finish(prepared, status)
                else:
                    prompt = tokenizer.apply_chat_template(
                        [{"role": "user", "content": source}],
                        source_lang=source_lang,
                        target_lang=target_lang,
                        add_generation_prompt=True,
                        tokenize=False,
                        **options,
                    )
                translated, cancelled = generate_translation(
                    model,
                    tokenizer,
                    prompt,
                    max_tokens,
                    sampler,
                    stream_generate,
                    generate,
                    request_id,
                    emit_partials,
                    cancel_event,
                    prompt_cache=prompt_cache,
                    cache_finalizer=cache_finalizer,
                )
            if cancelled:
                reply_to(request_id, cancelled=True)
            else:
                reply_to(request_id, translation=translated)
        except Exception as exc:
            reply_to(request_id, error=str(exc))
            return 1
        finally:
            cancellations.finish(request_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())
