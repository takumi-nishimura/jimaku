"""Local, opt-in Japanese reference audio to English speech, one request at a time."""

from __future__ import annotations

import base64
import hashlib
import io
import json
import os
import select
import stat
import sys
import wave
from pathlib import Path

RATE = 24_000
MAX_SECONDS = 60


def read_private_file(path: Path, limit: int) -> bytes:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or not 0 < info.st_size <= limit:
            raise ValueError("Invalid reference file")
        data = source.read(limit + 1)
        if len(data) != info.st_size:
            raise ValueError("Reference file changed")
        return data


def reference_data(audio: Path, transcript: Path) -> tuple[bytes, int, str]:
    return parse_reference(
        read_private_file(audio, 4 << 20), read_private_file(transcript, 4096)
    )


def parse_reference(wav: bytes, transcript: bytes) -> tuple[bytes, int, str]:
    text = transcript.decode("utf-8-sig").strip()
    if not any(c.isalnum() for c in text) or "\x00" in text:
        raise ValueError("Invalid reference transcript")
    with wave.open(io.BytesIO(wav), "rb") as wav_file:
        rate = wav_file.getframerate()
        frames = wav_file.getnframes()
        if not (
            wav_file.getnchannels() == 1
            and wav_file.getsampwidth() == 2
            and 8000 <= rate <= 48000
            and rate <= frames <= 30 * rate
        ):
            raise ValueError("Invalid reference WAV format")
        pcm = wav_file.readframes(frames)
        if len(pcm) != frames * 2 or not any(pcm):
            raise ValueError("Missing reference audio")
        return pcm, rate, text


def link_reference(state: Path, audio: Path, transcript: Path) -> None:
    if __package__:
        from .voice_profile import TTS_LINK, write_record
    else:
        from voice_profile import TTS_LINK, write_record

    if not audio.is_absolute() or not transcript.is_absolute():
        raise ValueError("Expected absolute reference paths")
    wav = read_private_file(audio, 4 << 20)
    text = read_private_file(transcript, 4096)
    parse_reference(wav, text)
    write_record(
        state / TTS_LINK,
        {
            "schema": 1,
            "audio": str(audio),
            "transcript": str(transcript),
            "audioSHA256": hashlib.sha256(wav).hexdigest(),
            "textSHA256": hashlib.sha256(text).hexdigest(),
        },
    )


def linked_reference(state: Path) -> tuple[bytes, int, str]:
    if __package__:
        from .voice_profile import TTS_LINK, read_record
    else:
        from voice_profile import TTS_LINK, read_record

    record = read_record(state / TTS_LINK)
    audio = Path(record["audio"])
    transcript = Path(record["transcript"])
    if not audio.is_absolute() or not transcript.is_absolute():
        raise ValueError("Expected absolute reference paths")
    wav = read_private_file(audio, 4 << 20)
    text = read_private_file(transcript, 4096)
    if (
        hashlib.sha256(wav).hexdigest() != record["audioSHA256"]
        or hashlib.sha256(text).hexdigest() != record["textSHA256"]
    ):
        raise ValueError("Reference changed since registration")
    # Parse the same bytes we verified, never reopen the supplied paths.
    return parse_reference(wav, text)


class Commands:
    """Poll between chunks without mixing buffered readline and select."""

    def __init__(self, fd: int):
        self.fd = fd
        self.pending = bytearray()

    def next(self, *, wait=True) -> dict | None:
        while b"\n" not in self.pending:
            if not wait and not select.select([self.fd], [], [], 0)[0]:
                return None
            data = os.read(self.fd, 65536)
            if not data:
                raise EOFError
            self.pending.extend(data)
            if len(self.pending) > 128 * 1024:
                raise ValueError("Oversized command")
        record, _, self.pending = self.pending.partition(b"\n")
        return json.loads(record)


def load(model_path: Path, reference: tuple[bytes, int, str]):
    from cohere_model import verify
    from voice_model import BASE

    if verify(model_path, BASE)[1] is not None:
        raise ValueError("Unverified model")

    import mlx.core as mx
    import numpy as np
    from mlx_audio.tts.utils import load_model
    from mlx_audio.utils import resample_audio

    pcm, rate, transcript = reference
    data = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0
    audio = mx.array(resample_audio(data, rate, RATE), dtype=mx.float32)
    model = load_model(model_path)
    if (
        model.sample_rate != RATE
        or model.config.tts_model_type != "base"
        or not model.speech_tokenizer.has_encoder
    ):
        raise ValueError("Not a reference-capable model")

    def generate(text: str, tokens: int = MAX_SECONDS * 25 // 2):
        mx.random.seed(42)
        for chunk in model.generate(
            text=" ".join(text.splitlines()),
            lang_code="english",
            ref_audio=audio,
            ref_text=transcript,
            stream=True,
            streaming_interval=0.32,
            max_tokens=tokens,
        ):
            samples = np.array(chunk.audio, dtype=np.float32).ravel()
            if chunk.sample_rate != RATE or not np.isfinite(samples).all():
                raise ValueError("Invalid synthesis result")
            if samples.size:
                yield (np.clip(samples, -1.0, 1.0) * 32767).astype("<i2").tobytes()

    # Precompile the encoder and decoder before accepting microphone input.
    # Warm-up PCM is not sent to the client or saved.
    if not list(generate("Okay.", 4)):
        raise ValueError("No warm-up audio")
    return generate


def serve(commands: Commands, generate, reply) -> None:
    reply(
        type="ready",
        protocol=1,
        version="jimaku-mlx-1",
        model={"task": "synthesis", "sample_rate": RATE},
    )
    while True:
        request = commands.next()
        if request is None or request["type"] == "cancel":
            # A client can cancel after the final chunk has already left the pipe.
            continue
        if (
            request["type"] != "synthesize"
            or request["language"] != "en"
            or "voice" in request
        ):
            raise ValueError("Invalid reference synthesis request")
        key = request["id"]
        count = 0
        for seq, pcm in enumerate(generate(request["text"])):
            control = commands.next(wait=False)
            if control is not None:
                if control != {"type": "cancel", "id": key}:
                    raise ValueError("Unexpected command during synthesis")
                reply(type="cancelled", id=key)
                break
            count += len(pcm) // 2
            if not pcm or len(pcm) % 2 or count > RATE * MAX_SECONDS:
                raise ValueError("Invalid PCM")
            reply(
                type="chunk", seq=seq, id=key, pcm=base64.b64encode(pcm).decode("ascii")
            )
        else:
            stop = "complete" if 0 < count < RATE * MAX_SECONDS else "length"
            reply(type="end", id=key, samples=count, stop=stop)


def main() -> None:
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    # Keep native library logs and any private input out of the reply channel.
    out = os.fdopen(os.dup(1), "w")
    with open(os.devnull, "w") as sink:
        os.dup2(sink.fileno(), 1)
        os.dup2(sink.fileno(), 2)

    def reply(**fields):
        print(json.dumps(fields), file=out, flush=True)

    commands = Commands(0)
    reason = "invalid_reference"
    try:
        config = commands.next()
        if config is None or config["type"] != "configure":
            raise ValueError("Missing reference")
        if config.get("ttsProfile") is True:
            if "audio" in config or "transcript" in config:
                raise ValueError("Conflicting references")
            reference = linked_reference(Path(os.environ["JIMAKU_STATE"]))
        else:
            reference = reference_data(
                Path(config["audio"]), Path(config["transcript"])
            )
        reason = "model_unavailable"
        generate = load(Path(sys.argv[1]), reference)
        reason = "synthesis_failed"
        serve(commands, generate, reply)
    except (EOFError, BrokenPipeError):
        return
    except Exception:
        reply(type="error", reason=reason)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
