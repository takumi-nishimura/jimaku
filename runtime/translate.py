"""Run the PFN MLX translation model for one jimaku session."""

import contextlib
import json
import queue
import signal
import sys
import threading
import time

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
):
    if stream_generate is not None:
        raw = ""
        last_partial = ""
        last_emit = 0.0
        for response in stream_generate(
            model,
            tokenizer,
            prompt=prompt,
            max_tokens=max_tokens,
            sampler=sampler,
        ):
            if cancel_event.is_set():
                return None, True
            piece = (
                response if isinstance(response, str) else getattr(response, "text", "")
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
                return None, True
            if hit_marker:
                break
        if cancel_event.is_set():
            return None, True
        return clean_output(raw, partial=False), False

    translated = clean_output(
        generate(
            model,
            tokenizer,
            prompt=prompt,
            max_tokens=max_tokens,
            sampler=sampler,
        ),
        partial=False,
    )
    if cancel_event.is_set():
        return None, True
    return translated, False


def main():
    model_dir, *languages = sys.argv[1:]
    default_source_lang, default_target_lang = languages if languages else (None, None)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    try:
        with contextlib.redirect_stdout(sys.stderr):
            import mlx_lm
            from mlx_lm import generate, load
            from mlx_lm.sample_utils import make_sampler

            stream_generate = getattr(mlx_lm, "stream_generate", None)
            loaded = load(
                model_dir,
                trust_remote_code=True,
                tokenizer_config={"trust_remote_code": True},
            )
            model, tokenizer = loaded[:2]
            sampler = make_sampler(temp=0)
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
