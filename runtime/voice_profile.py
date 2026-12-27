"""Keep the local speaker vector and optional synthesis links independent."""

from __future__ import annotations

import json
import math
import os
import resource
import stat
import struct
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path

if __package__:
    from .separation_model import ECAPA, assets
else:
    from separation_model import ECAPA, assets

PROFILE = "voice-profile.json"
TTS_LINK = "tts-link.json"
DIMENSIONS = 192
RATE = 16_000
MAX_BYTES = 30 * RATE * 4


def validate(vector) -> list[float]:
    if (
        not isinstance(vector, list)
        or len(vector) != DIMENSIONS
        or any(type(x) not in (int, float) or not -1 <= x <= 1 for x in vector)
        or not math.isclose(math.hypot(*vector), 1, abs_tol=1e-4)
    ):
        raise ValueError("Invalid voice profile vector")
    return vector


def private_file(info) -> None:
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != os.getuid()
        or info.st_mode & 0o077
        or info.st_nlink != 1
    ):
        raise ValueError("Unsafe voice profile")


def read_record(path: Path) -> dict:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as handle:
        private_file(os.fstat(fd))
        data = handle.read(16385)
    if len(data) > 16384:
        raise ValueError("Oversized profile")
    record = json.loads(data)
    if (
        not isinstance(record, dict)
        or type(record.get("schema")) is not int
        or record["schema"] != 1
    ):
        raise ValueError("Incompatible profile")
    return record


def load_profile(state: Path) -> list[float]:
    record = read_record(state / PROFILE)
    if record.get("model") != ECAPA.weights_sha256:
        raise ValueError("Incompatible voice profile")
    return validate(record.get("embedding"))


def save_profile(state: Path, vector: list[float]) -> None:
    record = {"schema": 1, "model": ECAPA.weights_sha256, "embedding": validate(vector)}
    write_record(state / PROFILE, record)


def write_record(path: Path, record: dict) -> None:
    # Publish atomically without replacing a concurrent enrolment or a symlink.
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=".voice-")
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(record, handle, allow_nan=False, ensure_ascii=False)
            handle.flush()
            os.fsync(handle.fileno())
        if os.stat(name).st_size > 16384:
            raise ValueError("Oversized profile")
        os.link(name, path)
    finally:
        os.unlink(name)


def forget(state: Path, *, tts: bool = False) -> None:
    path = state / (TTS_LINK if tts else PROFILE)
    try:
        private_file(path.lstat())
        path.unlink()
    except FileNotFoundError:
        pass


def load_encoder(state: Path):
    from importlib.metadata import version

    model = state / "models" / ECAPA.directory
    if (
        version("mlx-audio") != assets.MLX_AUDIO_VERSION
        or assets.verify(model, ECAPA)[1]
    ):
        raise RuntimeError("Missing ECAPA runtime")
    from mlx_audio.codec.models.ecapa_tdnn.speaker import EcapaSpeakerEmbeddingExtractor

    return EcapaSpeakerEmbeddingExtractor.from_pretrained(model).encode


def active_frames(pcm: bytes):
    import numpy as np

    audio = np.frombuffer(pcm, dtype="<f4")
    if not np.isfinite(audio).all() or (np.abs(audio) >= 0.999).mean() > 0.05:
        raise ValueError("Invalid or clipped samples")
    frames = audio[: len(audio) // 320 * 320].reshape(-1, 320)
    return frames[frames.std(axis=1) > 0.003]


def vector(encode, frames):
    import numpy as np

    result = np.asarray(encode(frames.reshape(-1)), dtype=np.float32).reshape(-1)
    validate(result.tolist())
    return result


def enroll(encode, pcm: bytes) -> list[float]:
    frames = active_frames(pcm)
    if len(frames) < 150:
        raise ValueError("Insufficient speech")
    mid = len(frames) // 2
    left, right = vector(encode, frames[:mid]), vector(encode, frames[mid:])
    if float(left @ right) < 0.5:
        raise ValueError("Inconsistent reference")
    return vector(encode, frames).tolist()


def matches(encode, pcm: bytes, reference: list[float]) -> bool:
    """Abstain unless both nonoverlapping halves support the same reference."""
    try:
        frames = active_frames(pcm)
        if len(frames) < 100:
            return False
        mid = len(frames) // 2
        left = vector(encode, frames[:mid])
        if float(left @ reference) < 0.55:
            return False
        right = vector(encode, frames[mid:])
        return float(right @ reference) >= 0.55 and float(left @ right) >= 0.5
    except ValueError:
        return False


class LiveVoices:
    """Keep at most eight anonymous anchors in this worker, for this run only."""

    def __init__(self, encode, reference):
        self.encode = encode
        self.reference = reference
        self.guests = {}

    def classify(self, pcm: bytes, number: int) -> str:
        import numpy as np

        # Zero denotes rapid switches between two numbers without silence or
        # overlap. All thirds must agree and none may resemble the user.
        count = 2 if number else 3
        try:
            frames = active_frames(pcm)
            if len(frames) < 50 * count:
                return "unknown"
            mid = len(frames) // 2
            chunks = (
                (frames[:mid], frames[mid:]) if number else np.array_split(frames, 3)
            )
            parts = np.array([vector(self.encode, x) for x in chunks])
        except ValueError:
            return "unknown"
        if np.min(parts @ parts.T) < 0.5:
            return "unknown"
        if self.reference is not None:
            similarity = parts @ self.reference
            if number and min(similarity) >= 0.55:
                return "self"
            if max(similarity) >= 0.35:
                return "unknown"

        # Keep an uncertainty band between reuse and creating a new label.
        # Do not update anchors with later guesses or return vectors to the UI.
        scores = {i: parts @ anchor for i, anchor in self.guests.items()}
        possible = [i for i, score in scores.items() if max(score) >= 0.35]
        if possible:
            if len(possible) == 1 and min(scores[possible[0]]) >= 0.55:
                return f"guest:{possible[0]}"
            return "unknown"
        if not number or number in self.guests:
            number = next((i for i in range(1, 9) if i not in self.guests), 0)
        if not number:
            return "unknown"
        anchor = parts.mean(axis=0)
        self.guests[number] = anchor / np.linalg.norm(anchor)
        return f"guest:{number}"


def read_pcm(stream, limit: int) -> bytes:
    header = stream.read(4)
    if not header:
        return b""
    (size,) = struct.unpack("<I", header)
    if not 0 < size <= limit or size % 4:
        raise ValueError("Invalid audio frame")
    pcm = stream.read(size)
    if len(pcm) != size:
        raise EOFError
    return pcm


def serve(action: str, state: Path, stream, emit) -> None:
    if action in ("tts-forget", "forget"):
        forget(state, tts=action == "tts-forget")
        emit("absent")
        return
    if action in ("tts-register", "tts-status"):
        if __package__:
            from .reference_voice import linked_reference, link_reference
        else:
            from reference_voice import linked_reference, link_reference

        if action == "tts-status":
            if not os.path.lexists(state / TTS_LINK):
                emit("absent")
                return
            linked_reference(state)
        else:
            if os.path.lexists(state / TTS_LINK):
                emit("exists")
                return
            emit("ready")
            line = stream.readline(16385)
            if not line.endswith(b"\n") or len(line) > 16384:
                raise ValueError("Invalid request")
            links = json.loads(line)
            link_reference(state, Path(links["audio"]), Path(links["transcript"]))
        emit("registered")
        return
    if action == "status":
        try:
            load_profile(state)
        except FileNotFoundError:
            emit("absent")
        else:
            emit("registered")
        return
    if action in ("live", "live-anonymous"):
        reference = load_profile(state) if action == "live" else None
        voices = LiveVoices(load_encoder(state), reference)
        emit("ready")
        while header := stream.read(1):
            pcm = read_pcm(stream, 6 * RATE * 4)
            if not pcm or header[0] > 8:
                raise ValueError("Invalid live speaker frame")
            emit(voices.classify(pcm, header[0]))
        return
    if action == "match":
        reference = load_profile(state)
        encode = load_encoder(state)
        emit("ready")
        while pcm := read_pcm(stream, 6 * RATE * 4):
            emit("self" if matches(encode, pcm, reference) else "unknown")
        return
    if action != "register":
        raise ValueError("Unknown action")
    if os.path.lexists(state / PROFILE):
        emit("exists")
        return
    encode = load_encoder(state)
    emit("ready")
    pcm = read_pcm(stream, MAX_BYTES)
    if not pcm:
        return
    try:
        reference = enroll(encode, pcm)
    except ValueError:
        emit("unsuitable")
        return
    save_profile(state, reference)
    emit("registered")


if __name__ == "__main__":
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    output = sys.stdout

    def reply(code):
        print(code, file=output, flush=True)

    try:
        with redirect_stdout(sys.stderr):
            serve(
                sys.argv[1], Path(os.environ["JIMAKU_STATE"]), sys.stdin.buffer, reply
            )
    except Exception:
        # Do not return audio, model diagnostics, embeddings or paths.
        reply("unavailable")
        raise SystemExit(1) from None
