"""Score the active side of synthetic intrusion trials through Jimaku's ASR worker."""

from __future__ import annotations

import json
import struct
import subprocess
from pathlib import Path

from benchmarks.asr import RATE, errors, units

NANO = "cohere-transcribe-2.0-nano"
COHERE = "cohere-transcribe-2.0"
HAAS = "haas-ja-v1.5"


def responses(lines: bytes, count: int) -> list[str]:
    """Require one completion per independent window, including empty transcripts."""
    messages = iter(map(json.loads, lines.splitlines()))
    ready = next(messages, {})
    if (
        ready.get("type") != "ready"
        or ready.get("backend") != "speechcpp"
        or ready.get("live_protocol") != 1
    ):
        raise ValueError("ASR worker not ready")
    result = []
    text = []
    for item in messages:
        if item.get("job_id") != len(result) + 1 or len(result) >= count:
            raise ValueError("ASR response out of order")
        if item.get("type") == "segment":
            text.append(item["raw_text"])
        elif item.get("type") == "chunk_done":
            result.append("".join(text))
            text.clear()
        else:
            raise ValueError("unexpected ASR response")
    if len(result) != count or text:
        raise ValueError("missing ASR completion")
    return result


def recognize(sdk: Path, model: str, language: str, windows: list) -> list[str]:
    # Send final OPAL windows without boundary context or a shared transcription.
    payload = bytearray()
    for job, window in enumerate(windows, start=1):
        if not 0 < len(window) <= 30 * RATE:
            raise ValueError("invalid ASR test interval")
        payload.extend(struct.pack("<4sIIIQ", b"OPAL", job, 0, len(window), 0))
        payload.extend(bytes(24))
        payload.extend(window.astype("<f4").tobytes())
    command = [
        str(sdk / "jimaku-speech-worker"),
        "--model",
        str(sdk / f"{model}.gguf"),
        "--language",
        language,
        "--device",
        "auto",
    ]
    if model in (NANO, COHERE):
        command += ["--transcript-mode", "verbatim"]
    result = subprocess.run(
        command, input=payload, stdout=subprocess.PIPE, check=True, timeout=180
    )
    return responses(result.stdout, len(windows))


def scores(sdk: Path, language: str, reference: str, windows: list) -> list[dict]:
    expected = units(reference, language)
    if not expected:
        raise ValueError("empty reference transcript")
    records: list[dict] = [{} for _ in windows]
    for name in [NANO, HAAS] if language == "ja" else [NANO]:
        texts = recognize(sdk, name, language, windows)
        for record, text in zip(records, texts, strict=True):
            observed = units(text, language)
            distance, lost, added = errors(expected, observed)
            record[name] = dict(
                edits=distance, deleted=lost, inserted=added, empty=not observed
            )
    return records
