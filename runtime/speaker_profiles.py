"""Explicit local speaker enrollment and conservative cross-recording suggestions."""

from __future__ import annotations

from collections import Counter, defaultdict
from contextlib import contextmanager
import fcntl
from functools import lru_cache
import hashlib
import heapq
import os
from pathlib import Path
import struct
import unicodedata
import uuid

if __package__:
    from . import session_watch, voice_profile as voice
    from .session_export import ExportCue
else:
    import session_watch
    import voice_profile as voice
    from session_export import ExportCue


def _name(value: object) -> str:
    if not isinstance(value, str):
        raise ValueError("話者名が不正です")
    name = unicodedata.normalize("NFC", value).strip()
    if not 1 <= len(name) <= 64 or any(
        not ch.isprintable() and ch != "　" for ch in value
    ):
        raise ValueError("話者名は制御文字を除く1〜64文字を指定してください")
    return name


@lru_cache(maxsize=1)
def _encoder(state: Path):
    """Reuse only the model during a multi-recording CLI sync, never the gallery."""
    try:
        return voice.load_encoder(state)
    except (ImportError, FileNotFoundError, RuntimeError) as exc:
        raise RuntimeError(
            "話者照合を準備できません．ソースディレクトリで ./jimaku setup profile を実行してください"
        ) from exc


@contextmanager
def _store(state: Path, *, create=False):
    """Serialize changes and keep the gallery independent of self and TTS."""
    root = state / "speaker-profiles"
    if create:
        root.mkdir(mode=0o700, exist_ok=True)
    try:
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        yield root, {}
        return
    try:
        info = os.fstat(fd)
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("話者登録の保存先の権限を確認してください")
        fcntl.flock(fd, fcntl.LOCK_EX)
        records = {}
        for path in root.glob("*.json"):
            record = voice.read_record(path)
            if (
                _name(record.get("name")) != record["name"]
                or not isinstance(record.get("session"), str)
                or not isinstance(record.get("audio"), str)
                or type(record.get("speaker")) is not int
            ):
                raise ValueError("保存された話者情報が不正です")
            records[path] = record
        yield root, records
    finally:
        os.close(fd)


def profiles(state: Path) -> dict[str, int]:
    """Return enrollment counts without exposing vectors or source recordings."""
    with _store(state) as (_, records):
        return dict(sorted(Counter(r["name"] for r in records.values()).items()))


def forget(state: Path, name: str) -> None:
    name = _name(name)
    with _store(state) as (_, records):
        for path, record in records.items():
            if record["name"] == name:
                path.unlink()


# Both AVAudioFile and the Android importer write this CAF description:
# little-endian float32 PCM, 16 kHz mono, one frame per packet.
_HEADER = struct.pack(
    ">4sHH4sqd4sIIIII", b"caff", 1, 0, b"desc", 32, voice.RATE, b"lpcm", 3, 4, 1, 1, 32
)


def _pcm_extent(audio) -> tuple[int, int]:
    """Locate PCM without depending on a fixed CAF metadata size."""
    size = os.fstat(audio.fileno()).st_size
    if audio.read(len(_HEADER)) != _HEADER:
        raise ValueError("Jimakuの16 kHzモノラル録音を指定してください")
    while audio.tell() + 12 <= size:
        kind, length = struct.unpack(">4sq", audio.read(12))
        if length < 0 or length > size - audio.tell():
            break
        if kind == b"data":
            if length <= 4 or length % 4:
                break
            return audio.tell() + 4, length // 4 - 1  # Skip the edit count.
        audio.seek(length, os.SEEK_CUR)
    raise ValueError("録音データが不完全です")


@contextmanager
def _recording(folder: Path):
    directory, metadata = session_watch.ordinary_session(folder)
    session = metadata.get("id")
    if not metadata.get("recording") or not isinstance(session, str) or not session:
        raise ValueError("元の録音フォルダを指定してください")
    with session_watch.open_session_file(directory / "audio.caf") as audio:
        offset, count = _pcm_extent(audio)
        # Reimports can have fresh session IDs and different CAF metadata.
        digest = hashlib.sha256()
        audio.seek(offset)
        remaining = count * 4
        while remaining:
            chunk = audio.read(min(remaining, 1 << 20))
            if not chunk:
                raise ValueError("録音データが不完全です")
            digest.update(chunk)
            remaining -= len(chunk)
        yield audio, offset, count, session, digest.hexdigest()


def _windows(cues: list[ExportCue], samples: int):
    """Keep non-overlapping cues and split long turns like VoiceTimeline."""
    owned = {c.speaker for c in cues if c.is_self}
    windows = defaultdict(list)
    ordered = sorted(cues, key=lambda c: c.start)
    previous_end = 0
    for i, cue in enumerate(ordered):
        start = round(cue.start * voice.RATE)
        end = round(cue.end * voice.RATE)
        overlap = start < previous_end or (
            i + 1 < len(ordered) and end > round(ordered[i + 1].start * voice.RATE)
        )
        previous_end = max(previous_end, end)
        if (
            overlap
            or not cue.speaker
            or cue.speaker in owned
            or end > samples
            or end - start < 2 * voice.RATE
        ):
            continue
        length = end - start
        n = (length + 6 * voice.RATE - 1) // (6 * voice.RATE)
        for part in range(n):
            a = start + length * part // n
            b = start + length * (part + 1) // n
            windows[cue.speaker].append((a, b))
    return windows


def _clips(audio, offset, windows, minimum):
    for a, b in windows:
        audio.seek(offset + a * 4)
        pcm = audio.read((b - a) * 4)
        if len(pcm) != (b - a) * 4:
            raise ValueError("録音データが不完全です")
        try:
            frames = voice.active_frames(pcm)
        except ValueError:
            continue
        if len(frames) >= minimum:
            yield len(frames), pcm


def _vectors(encode, audio, offset, windows, *, enroll=False):
    """Rank by active frames but preserve the original waveform for ECAPA."""
    import numpy as np

    clips = _clips(audio, offset, windows, 100)
    selected = heapq.nlargest(3 if enroll else 8, clips, key=lambda x: x[0])
    if enroll:
        # Keep at least six seconds of active speech even when ASR splits a
        # speaker into short sentences. Never discard a conflicting third vote.
        if len(selected) < 3 and sum(frames >= 150 for frames, _ in selected) < 2:
            raise ValueError(
                "有声音が3秒以上の区間を2つ，または2秒以上の区間を3つ確保してください"
            )
    return [
        voice.vector(encode, np.frombuffer(pcm, dtype="<f4")) for _, pcm in selected
    ]


def _center(vectors):
    import numpy as np

    center = np.mean(vectors, axis=0)
    return center / max(np.linalg.norm(center), 1e-8)


def register(
    state: Path, folder: Path, cues: list[ExportCue], speaker: int, name: str
) -> None:
    name = _name(name)
    if type(speaker) is not int or speaker < 1:
        raise ValueError("話者番号が不正です")
    with _recording(folder) as (audio, offset, count, session, digest):
        windows = _windows(cues, count).get(speaker, [])
        if len(windows) < 2:
            raise ValueError("登録には単独の発話区間が2つ以上必要です")
        vectors = _vectors(_encoder(state), audio, offset, windows, enroll=True)
    if len(vectors) < 2 or any(
        float(v @ w) < 0.50 for i, v in enumerate(vectors) for w in vectors[:i]
    ):
        raise ValueError("同じ話者の明瞭な音声を十分に確認できませんでした")
    embedding = voice.validate(_center(vectors).tolist())
    with _store(state, create=True) as (root, records):
        for other in records.values():
            if (other["session"] == session or other["audio"] == digest) and (
                other["speaker"] == speaker or other["name"] == name
            ):
                raise ValueError("この録音の話者は登録済みです")
        voice.write_record(
            root / f"{uuid.uuid4()}.json",
            dict(
                schema=1,
                model=voice.ECAPA.weights_sha256,
                name=name,
                speaker=speaker,
                session=session,
                audio=digest,
                embedding=embedding,
            ),
        )


def _candidate(vectors, references: dict) -> str | None:
    """Require independent agreement and reject competing labels."""
    if len(vectors) < 2:
        return None
    votes = []
    for vector in vectors:
        ranked = sorted(
            ((float(vector @ ref), name) for name, ref in references.items()),
            reverse=True,
        )
        score, name = ranked[0]
        if score >= 0.55 and (len(ranked) == 1 or score - ranked[1][0] >= 0.15):
            votes.append(name)
    if len(set(votes)) == 1 and len(votes) * 3 >= len(vectors) * 2:
        return votes[0]
    return None


def suggest(state: Path, folder: Path, cues: list[ExportCue]) -> dict[int, str]:
    """Return tentative local labels. Never update a reference from a match."""
    with _store(state) as (_, records):
        if not records:
            return {}
    result = {}
    with _recording(folder) as (audio, offset, count, session, digest):
        grouped = defaultdict(list)
        for record in records.values():
            if record["session"] == session or record["audio"] == digest:
                continue
            if record.get("model") != voice.ECAPA.weights_sha256:
                raise ValueError("登録した話者のモデルが一致しません")
            grouped[record["name"]].append(voice.validate(record.get("embedding")))
        if not grouped:
            return {}
        references = {name: _center(group) for name, group in grouped.items()}
        windows_by_speaker = _windows(cues, count)
        if not any(len(w) >= 2 for w in windows_by_speaker.values()):
            return {}
        encode = _encoder(state)
        for speaker, windows in windows_by_speaker.items():
            if len(windows) < 2:
                continue
            name = _candidate(_vectors(encode, audio, offset, windows), references)
            if name:
                result[speaker] = name
    return result
