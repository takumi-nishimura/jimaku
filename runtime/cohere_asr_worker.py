"""Serve local Cohere Transcribe 2.0 inference over the jimaku ASR protocol."""

from __future__ import annotations

import argparse
import json
import struct
import sys
import unicodedata
from contextlib import redirect_stdout
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Protocol, TextIO, TypedDict

SAMPLE_RATE = 16_000
HEADER = struct.Struct("<4sIIIQ")
LIVE_METADATA = struct.Struct("<IIIIII")
BOUNDARY_CONTEXT = 1 << 1
REDETECT_LANGUAGE = 1 << 3
COHERE_JAPANESE = 1 << 4
COHERE_ENGLISH = 1 << 5
LANGUAGE_HINTS = {0: None, COHERE_JAPANESE: "ja", COHERE_ENGLISH: "en"}


@dataclass(frozen=True)
class Request:
    job_id: int
    epoch: int
    pcm: bytes
    span: tuple[int, int]
    redetect_language: bool
    language_hint: str | None = None


class Word(TypedDict):
    word: str
    start: float
    end: float


class TimedSegment(TypedDict):
    text: str
    words: list[Word]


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
        job_id, epoch, pcm, span, bool(flags & REDETECT_LANGUAGE), LANGUAGE_HINTS[hint]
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


def trim_segment(
    segment: TimedSegment, start_s: float, end_s: float, separator: str
) -> str:
    words = segment["words"]
    selected = [
        index
        for index, word in enumerate(words)
        if start_s <= (word["start"] + word["end"]) / 2 < end_s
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


def recognize(request: Request, generate: Generate, language: str) -> str:
    first, last = request.span
    if first == last:
        return ""
    if first == 0 and last * 4 == len(request.pcm):
        return generate(
            request.pcm, language=language, word_timestamps=False
        ).text.strip()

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
            return ""
        if any(segment["words"] for segment in result.segments):
            script = infer_language(result.text) if language == "auto" else language
            separator = "" if script == "ja" else " "
            parts = [
                trim_segment(
                    segment, first / SAMPLE_RATE, last / SAMPLE_RATE, separator
                )
                for segment in result.segments
            ]
            return separator.join(part for part in parts if part)

    # If the transcript could not be aligned, retry with the target audio alone.
    target = request.pcm[first * 4 : last * 4]
    return generate(target, language=language, word_timestamps=False).text.strip()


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
        text = recognize(request, generate, hint or cached or language)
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
                transcript_mode="verbatim",
            )

        serve(sys.stdin.buffer, outgoing, generate, args.language)


if __name__ == "__main__":
    main()
