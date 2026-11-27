"""Run the PFN MLX translation model for one jimaku session."""

import contextlib
import json
import signal
import sys
import time

OUT = sys.stdout
MARKERS = ("<|plamo:tag|>", "<|plamo:bos|>", "<|plamo:eos|>")
PARTIAL_INTERVAL_SECONDS = 0.06
PARTIAL_CHUNK_STRIDE = 4


def reply(**message):
    OUT.write(json.dumps(message, ensure_ascii=False) + "\n")
    OUT.flush()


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

    reply(ready=True)
    for line in sys.stdin:
        try:
            request = json.loads(line)
            source = request["source"]
            source_lang = request.get("sourceLanguage", default_source_lang)
            target_lang = request.get("targetLanguage", default_target_lang)
            context = request.get("context") or ""
            stream = bool(request.get("stream", False))
            options = {"context": context} if context else {}
            max_tokens = compute_max_tokens(source)
            with contextlib.redirect_stdout(sys.stderr):
                prompt = tokenizer.apply_chat_template(
                    [{"role": "user", "content": source}],
                    source_lang=source_lang,
                    target_lang=target_lang,
                    add_generation_prompt=True,
                    tokenize=False,
                    **options,
                )
                if stream and stream_generate is not None:
                    raw = ""
                    last_partial = ""
                    chunks_since_emit = 0
                    last_emit = time.monotonic()
                    for response in stream_generate(
                        model,
                        tokenizer,
                        prompt=prompt,
                        max_tokens=max_tokens,
                        sampler=sampler,
                    ):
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
                        chunks_since_emit += 1
                        now = time.monotonic()
                        if (
                            cleaned
                            and cleaned != last_partial
                            and (
                                chunks_since_emit >= PARTIAL_CHUNK_STRIDE
                                or (now - last_emit) >= PARTIAL_INTERVAL_SECONDS
                            )
                        ):
                            reply(partial=cleaned)
                            last_partial = cleaned
                            chunks_since_emit = 0
                            last_emit = now
                        if hit_marker:
                            break
                    translated = clean_output(raw, partial=False)
                else:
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
            reply(translation=translated)
        except Exception as exc:
            reply(error=str(exc))
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
