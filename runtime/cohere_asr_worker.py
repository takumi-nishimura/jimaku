"""Serve local Cohere Transcribe 2.0 inference over the jimaku ASR protocol."""

from __future__ import annotations

import argparse
import json
import math
import struct
import sys
import unicodedata
from contextlib import redirect_stdout
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, NotRequired, Protocol, TextIO, TypedDict

SAMPLE_RATE = 16_000
HEADER = struct.Struct("<4sIIIQ")
LIVE_METADATA = struct.Struct("<IIIIII")
BOUNDARY_CONTEXT = 1 << 1
REDETECT_LANGUAGE = 1 << 3
COHERE_JAPANESE = 1 << 4
COHERE_ENGLISH = 1 << 5
COMPLETE_FORCED_BOUNDARY = 1 << 6
RECORDING = 1 << 7
LANGUAGE_HINTS = {0: None, COHERE_JAPANESE: "ja", COHERE_ENGLISH: "en"}
MAX_CONTINUATION_MS = 600
MAX_CONTINUATION_WORDS = 3
MAX_CONTINUATION_JAPANESE_WORDS = 8


@dataclass(frozen=True)
class Request:
    job_id: int
    epoch: int
    pcm: bytes
    span: tuple[int, int]
    redetect_language: bool
    language_hint: str | None = None
    complete_forced_boundary: bool = False
    recording: bool = False


class Word(TypedDict):
    word: str
    start: float
    end: float
    suspect: NotRequired[bool]
    tokens: NotRequired[list[Word]]


class TimedSegment(TypedDict):
    text: str
    words: list[Word]


class Continuation(TypedDict):
    continuation_text: str
    continuation_end_ms: int


class Transcript(Protocol):
    text: str
    segments: list[TimedSegment]


class Generate(Protocol):
    def __call__(
        self, pcm: bytes, *, language: str, word_timestamps: bool
    ) -> Transcript: ...


def read_exact(stream: BinaryIO, size: int) -> bytes:
    data = stream.read(size)
    if len(data) != size:
        raise ValueError("Truncated ASR request")
    return data


def read_request(stream: BinaryIO) -> Request | None:
    first = stream.read(1)
    if not first:
        return None
    magic, job_id, epoch, sample_count, _ = HEADER.unpack(
        first + read_exact(stream, HEADER.size - 1)
    )
    if magic not in (b"OPAL", b"OPAS"):
        raise ValueError("Expected OPAL or OPAS request magic")
    if sample_count == 0:
        return None
    if sample_count > 30 * SAMPLE_RATE:
        raise ValueError("ASR request exceeds 30 seconds")

    flags = 0
    span = (0, sample_count)
    if magic == b"OPAL":
        flags, _, start_ms, end_ms, prompt_size, _ = LIVE_METADATA.unpack(
            read_exact(stream, LIVE_METADATA.size)
        )
        if prompt_size > 4096:
            raise ValueError("ASR prompt exceeds 4096 bytes")
        prompt = read_exact(stream, prompt_size).decode("utf-8")
        if "\0" in prompt:
            raise ValueError("NUL in ASR prompt")
        # Cohere has no text prompt input. Consume it to keep the pipe aligned.
        if flags & BOUNDARY_CONTEXT:
            if start_ms > end_ms:
                raise ValueError("ASR span starts after its end")
            span = (
                min(sample_count, start_ms * (SAMPLE_RATE // 1000)),
                min(sample_count, end_ms * (SAMPLE_RATE // 1000)),
            )
    hint = flags & (COHERE_JAPANESE | COHERE_ENGLISH)
    if hint not in LANGUAGE_HINTS:
        raise ValueError("Conflicting Cohere language hints")
    pcm = read_exact(stream, sample_count * 4)
    return Request(
        job_id,
        epoch,
        pcm,
        span,
        bool(flags & REDETECT_LANGUAGE),
        LANGUAGE_HINTS[hint],
        bool(flags & COMPLETE_FORCED_BOUNDARY),
        bool(flags & RECORDING),
    )


def infer_language(text: str) -> str | None:
    latin = False
    for char in text:
        if not char.isalpha():
            continue
        name = unicodedata.name(char, "").removeprefix("HALFWIDTH ")
        if name.startswith(("HIRAGANA ", "KATAKANA ", "CJK ")):
            return "ja"
        latin |= name.removeprefix("FULLWIDTH ").startswith("LATIN ")
    return "en" if latin else None


def midpoint(word: Word) -> float:
    return (word["start"] + word["end"]) / 2


def trim_segment(
    segment: TimedSegment, start_s: float, end_s: float, separator: str
) -> str:
    words = segment["words"]
    selected = [
        index for index, word in enumerate(words) if start_s <= midpoint(word) < end_s
    ]
    if not selected:
        return ""

    # The aligner omits standalone punctuation and normalizes some token pieces.
    # Keep original spacing and punctuation whenever the pieces map back to the text.
    text = segment["text"]
    offsets = []
    cursor = 0
    for word in words:
        part = word["word"].strip()
        offset = text.find(part, cursor)
        if not part or offset < 0:
            return separator.join(words[index]["word"].strip() for index in selected)
        offsets.append(offset)
        cursor = offset + len(part)
    first, last = selected[0], selected[-1]
    start = offsets[first] if first else 0
    end = offsets[last + 1] if last + 1 < len(offsets) else len(text)
    return text[start:end].strip()


ENGLISH_TERMINAL_BREAKS = (",", ";", ":", ".", "?", "!", "…")
ENGLISH_CONTINUATION_BREAKS = (",", ";", ":", ".", "?", "!")
JAPANESE_BREAKS = (
    ",",
    ";",
    ":",
    ".",
    "?",
    "!",
    "…",
    "‥",
    "．",
    "。",
    "、",
    "？",
    "！",
)


def complete_boundary(
    segments: list[TimedSegment], text: str, cut_ms: int, script: str
) -> Continuation | None:
    terminal_breaks = ENGLISH_TERMINAL_BREAKS if script == "en" else JAPANESE_BREAKS
    continuation_breaks = (
        ENGLISH_CONTINUATION_BREAKS if script == "en" else JAPANESE_BREAKS
    )
    if not text or text.endswith(terminal_breaks):
        return None
    separator = "" if script == "ja" else " "
    cut = cut_ms / 1000
    for segment in segments:
        words = segment["words"]
        split = next((i for i, word in enumerate(words) if midpoint(word) >= cut), None)
        if split is None or split == 0:
            continue
        if script == "en" and not words[split]["word"].lstrip()[:1].islower():
            continue
        # Require an aligned word beyond the break. The last word of the audio
        # window may be clipped or have punctuation supplied by the recognizer.
        max_words = (
            MAX_CONTINUATION_JAPANESE_WORDS
            if script == "ja"
            else MAX_CONTINUATION_WORDS
        )
        for i in range(split, min(split + max_words, len(words) - 1)):
            end_ms = math.ceil(words[i]["end"] * 1000)
            end = end_ms / 1000
            if end_ms - cut_ms > MAX_CONTINUATION_MS:
                break
            if not (cut <= midpoint(words[i]) < end <= midpoint(words[i + 1])):
                continue
            prefix = trim_segment(segment, cut, end, separator)
            if prefix.endswith(continuation_breaks):
                return {
                    "continuation_text": f"{text}{separator}{prefix}",
                    "continuation_end_ms": end_ms,
                }
    return None


def timed_pieces(
    segments: list[TimedSegment], first: float, last: float, separator: str
) -> list[Word]:
    """Preserve punctuation while splitting only at pauses inside the owned span."""
    pieces: list[Word] = []
    for segment in segments:
        words = [w for w in segment["words"] if first <= midpoint(w) < last]
        group = 0
        lower = first
        for index, word in enumerate(words):
            if index + 1 < len(words) and words[index + 1]["start"] - word["end"] < 0.6:
                continue
            upper = midpoint(words[index + 1]) if index + 1 < len(words) else last
            text = trim_segment(segment, lower, upper, separator)
            if text:
                pieces.append(
                    {
                        "word": text,
                        "tokens": words[group : index + 1],
                        "start": max(first, words[group]["start"]),
                        "end": min(last, word["end"]),
                        "suspect": any(
                            w["end"] - w["start"] > 2.5
                            for w in words[group : index + 1]
                        ),
                    }
                )
            lower = upper
            group = index + 1
    return pieces


def recognize(
    request: Request,
    generate: Generate,
    language: str,
    pieces: list[Word] | None = None,
    context: dict[str, str] | None = None,
) -> tuple[str, Continuation | None]:
    first, last = request.span
    if first == last:
        return "", None
    if not request.recording and first == 0 and last * 4 == len(request.pcm):
        text = generate(
            request.pcm, language=language, word_timestamps=False
        ).text.strip()
        return text, None

    try:
        result = generate(request.pcm, language=language, word_timestamps=True)
    except ValueError as error:
        if not str(error).startswith(
            (
                "Not enough audio frames",
                "No feasible word boundary alignment",
                "Piece outside CTC vocabulary",
            )
        ):
            raise
        print(f"Cohere alignment failed: {error}", file=sys.stderr)
    else:
        if not result.text.strip():
            return "", None
        if any(segment["words"] for segment in result.segments):
            inferred_script = infer_language(result.text)
            script = inferred_script if language == "auto" else language
            separator = "" if script == "ja" else " "
            parts = [
                trim_segment(
                    segment, first / SAMPLE_RATE, last / SAMPLE_RATE, separator
                )
                for segment in result.segments
            ]
            text = separator.join(part for part in parts if part)
            if request.recording and pieces is not None:
                pieces.extend(
                    timed_pieces(
                        result.segments,
                        first / SAMPLE_RATE,
                        last / SAMPLE_RATE,
                        separator,
                    )
                )
                if context is not None and (first > 0 or last * 4 < len(request.pcm)):
                    context["untrimmed"] = result.text
            continuation = None
            completion_script = script
            if language != "auto" and inferred_script not in (None, language):
                completion_script = None
            if request.complete_forced_boundary and completion_script in ("en", "ja"):
                continuation = complete_boundary(
                    result.segments,
                    text,
                    last // (SAMPLE_RATE // 1000),
                    completion_script,
                )
            return text, continuation

    # If the transcript could not be aligned, retry with the target audio alone.
    target = request.pcm[first * 4 : last * 4]
    return generate(target, language=language, word_timestamps=False).text.strip(), None


def serve(
    incoming: BinaryIO, outgoing: TextIO, generate: Generate, language: str
) -> None:
    def emit(event: dict[str, object]) -> None:
        print(json.dumps(event, ensure_ascii=False), file=outgoing, flush=True)

    emit(
        {"type": "ready", "backend": "cohere", "live_protocol": 1, "vad_loaded": False}
    )
    cached = None
    while (request := read_request(incoming)) is not None:
        if request.redetect_language:
            cached = None
        hint = request.language_hint if language == "auto" else None
        pieces: list[Word] = []
        context: dict[str, str] = {}
        text, continuation = recognize(
            request, generate, hint or cached or language, pieces, context
        )
        done: dict[str, object] = {
            "type": "chunk_done",
            "job_id": request.job_id,
            "segments": int(bool(text)),
        }
        if text:
            emit(
                {
                    "type": "segment",
                    "job_id": request.job_id,
                    "epoch": request.epoch,
                    "raw_text": text,
                    "start_s": request.span[0] / SAMPLE_RATE,
                    "end_s": request.span[1] / SAMPLE_RATE,
                    **({"pieces": pieces} if request.recording else {}),
                    **context,
                    **(continuation or {}),
                }
            )
            if hint is not None:
                done["language"] = hint
            elif language != "auto":
                done["language"] = language
            elif inferred := infer_language(text):
                cached = cached or inferred
                done["language"] = cached
        emit(done)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--language", choices=("ja", "en", "auto"), default="auto")
    parser.add_argument(
        "--transcript-mode", choices=("verbatim", "clean"), default="verbatim"
    )
    args = parser.parse_args()
    model_path = args.model.resolve()
    if not (model_path / "config.json").is_file():
        parser.error("--model must point to a local MLX snapshot directory")

    # Keep any Python library logs off the JSONL stream.
    outgoing = sys.stdout
    with redirect_stdout(sys.stderr):
        import numpy as np
        from mlx_audio.stt import load

        model = load(model_path, strict=True)

        def generate(pcm: bytes, *, language: str, word_timestamps: bool) -> Transcript:
            return model.generate(
                np.frombuffer(pcm, dtype="<f4"),
                sample_rate=SAMPLE_RATE,
                language=language,
                word_timestamps=word_timestamps,
                transcript_mode=args.transcript_mode,
            )

        serve(sys.stdin.buffer, outgoing, generate, args.language)


if __name__ == "__main__":
    main()
