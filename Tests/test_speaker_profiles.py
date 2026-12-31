"""Check opt-in cross-recording suggestions with synthetic PCM and embeddings."""

import json
from pathlib import Path
import struct

import pytest

from runtime import speaker_profiles as speakers
from runtime.session_export import ExportCue


def recording(root: Path, tag, tones=(1, 1), *, pad=b"test"):
    """Build 3s clips at distinguishable amplitudes, plus a recording-specific tail."""
    directory = root / str(tag)
    directory.mkdir()
    (directory / "session.json").write_text(
        json.dumps(dict(schema=1, id=str(tag), recording=True))
    )
    audio = b"".join(
        struct.pack("<ff", tone / 100, -tone / 100) * 24000 for tone in tones
    ) + struct.pack("<f", tag / 1000)
    (directory / "audio.caf").write_bytes(
        b"caff\x00\x01\x00\x00desc"
        + struct.pack(">qd4s5I", 32, 16000, b"lpcm", 3, 4, 1, 1, 32)
        + b"free"
        + struct.pack(">q", len(pad))
        + pad
        + b"data"
        + struct.pack(">qI", len(audio) + 4, 0)
        + audio
    )
    return directory


def cue(start, speaker=1, *, end=None, own=False):
    return ExportCue(
        start, start + 3 if end is None else end, speaker, "test", None, own
    )


@pytest.fixture
def gallery(tmp_path, monkeypatch):
    np = pytest.importorskip("numpy")

    def encode(audio):
        tone = round(float(audio[0]) * 100)
        if tone == 3:
            return [0.8, 0.6] + [0.0] * 190
        if tone == 4:
            return [0.75, 0.6614378278] + [0.0] * 190
        return np.eye(192)[tone - 1]

    monkeypatch.setattr(speakers.voice, "load_encoder", lambda state: encode)
    return tmp_path


def test_private_opt_in_and_forget(gallery, capsys):
    state = gallery
    original = recording(state, 1)
    cues = [cue(0), cue(3)]
    folder = state / "speaker-profiles"
    assert speakers.profiles(state) == {}
    assert speakers.suggest(state, original, cues) == {}
    assert not folder.exists()
    speakers.voice.save_profile(state, [1.0] + [0.0] * 191)
    speakers.register(state, original, cues, 1, "  西村　太郎  ")
    assert folder.stat().st_mode & 0o777 == 0o700
    record = next(folder.glob("*.json"))
    assert record.stat().st_mode & 0o777 == 0o600
    assert str(original) not in record.read_text()
    assert speakers.suggest(state, original, cues) == {}
    other = recording(state, 2)
    before = record.read_bytes()
    assert speakers.suggest(state, other, [cue(0, 5), cue(3, 5)]) == {5: "西村　太郎"}
    assert record.read_bytes() == before
    speakers.register(state, other, cues, 1, "西村　太郎")
    speakers.register(state, recording(state, 3, (2, 2)), cues, 1, "相手")
    assert speakers.profiles(state) == {"西村　太郎": 2, "相手": 1}
    speakers.forget(state, "西村　太郎")
    assert speakers.profiles(state) == {"相手": 1}
    assert len(list(folder.iterdir())) == 1
    assert speakers.voice.load_profile(state)[0] == 1
    assert capsys.readouterr() == ("", "")


def test_reimport_and_duplicate_identity_do_not_leak(gallery):
    cues = [cue(0), cue(3)]
    original = recording(gallery, 1)
    speakers.register(gallery, original, cues, 1, "Name")
    copy = recording(gallery, 2, pad=b"new metadata")
    (copy / "audio.caf").write_bytes(
        (copy / "audio.caf").read_bytes()[:-4] + struct.pack("<f", 0.001)
    )
    assert speakers.suggest(gallery, copy, cues) == {}
    for folder, name in [(original, "Name"), (original, "other"), (copy, "Name")]:
        with pytest.raises(ValueError, match="登録済み"):
            speakers.register(gallery, folder, cues, 1, name)
    assert speakers.profiles(gallery) == {"Name": 1}


@pytest.mark.parametrize("tones", [(1, 2), (0, 1), (100, 1)])
def test_reject_inconsistent_silent_or_clipped_enrollment(gallery, tones):
    with pytest.raises(ValueError):
        speakers.register(
            gallery, recording(gallery, 1, tones), [cue(0), cue(3)], 1, "test"
        )
    assert speakers.profiles(gallery) == {}


def test_abstain_for_conflicts_near_ties_and_unknowns(gallery):
    cues = [cue(0), cue(3)]
    speakers.register(gallery, recording(gallery, 1), cues, 1, "A")
    speakers.register(gallery, recording(gallery, 2, (2, 2)), cues, 1, "B")
    assert (
        speakers.suggest(gallery, recording(gallery, 3, (1, 1, 2)), cues + [cue(6)])
        == {}
    )
    assert speakers.suggest(gallery, recording(gallery, 4, (3, 3)), cues) == {1: "A"}
    assert speakers.suggest(gallery, recording(gallery, 5, (4, 4)), cues) == {}
    assert speakers.suggest(gallery, recording(gallery, 6, (5, 5)), cues) == {}
    assert speakers.suggest(gallery, recording(gallery, 7, (2, 2)), cues) == {1: "B"}


def test_multiple_speakers_and_long_turns(gallery):
    cues = [cue(0), cue(3), cue(6, 2), cue(9, 2)]
    source = recording(gallery, 1, (1, 1, 2, 2))
    speakers.register(gallery, source, cues, 1, "A")
    speakers.register(gallery, source, cues, 2, "B")
    meeting = recording(gallery, 2, (2, 2, 1, 1))
    assert speakers.suggest(gallery, meeting, cues) == {1: "B", 2: "A"}
    long = recording(gallery, 3, (2, 2, 2))
    assert speakers.suggest(gallery, long, [cue(0, 7, end=9)]) == {7: "B"}


@pytest.mark.parametrize(
    "cues",
    [
        [cue(0), cue(3, None)],
        [cue(0), cue(3, own=True)],
        [cue(0), cue(3, end=4)],
        [cue(0), cue(3), cue(3.2, 2, end=3.4)],
        [cue(0), cue(3), cue(2, None, end=3.2)],
    ],
)
def test_reject_short_overlapping_unknown_and_self(gallery, cues):
    folder = recording(gallery, 1)
    with pytest.raises(ValueError):
        speakers.register(gallery, folder, cues, 1, "speaker")


def test_unsafe_files_and_sessions_are_not_followed(gallery):
    folder = recording(gallery, 1)
    cues = [cue(0), cue(3)]
    (folder / ".confidential").touch()
    with pytest.raises(ValueError):
        speakers.register(gallery, folder, cues, 1, "speaker")
    (folder / ".confidential").unlink()
    (folder / "audio.caf").rename(folder / "original")
    (folder / "audio.caf").symlink_to(folder / "original")
    with pytest.raises(OSError):
        speakers.register(gallery, folder, cues, 1, "speaker")
    (gallery / "speaker-profiles").symlink_to(folder)
    with pytest.raises(OSError):
        speakers.profiles(gallery)


def test_private_and_model_checks(gallery):
    cues = [cue(0), cue(3)]
    speakers.register(gallery, recording(gallery, 1), cues, 1, "一郎")
    path = next((gallery / "speaker-profiles").glob("*.json"))
    path.chmod(0o644)
    with pytest.raises(ValueError):
        speakers.forget(gallery, "一郎")
    path.chmod(0o600)
    data = json.loads(path.read_text())
    data["model"] = "other"
    path.write_text(json.dumps(data))
    with pytest.raises(ValueError, match="モデル"):
        speakers.suggest(gallery, recording(gallery, 2), cues)
    speakers.forget(gallery, "一郎")
    assert not path.exists()


def test_registration_from_three_short_consistent_windows_only(gallery):
    cues = [cue(i, end=i + 2.5) for i in (0, 3, 6)]
    folder = recording(gallery, 1, (1, 1, 1))
    with pytest.raises(ValueError, match="有声音"):
        speakers.register(gallery, folder, cues[:2], 1, "test")
    with pytest.raises(ValueError, match="同じ話者"):
        speakers.register(gallery, recording(gallery, 2, (1, 2, 1)), cues, 1, "test")
    speakers.register(gallery, folder, cues, 1, "test")
    assert speakers.profiles(gallery) == {"test": 1}


def test_batch_shares_model_but_reloads_registrations(gallery, monkeypatch):
    load = speakers.voice.load_encoder
    calls = []

    def counted(state):
        calls.append(state)
        return load(state)

    monkeypatch.setattr(speakers.voice, "load_encoder", counted)
    cues = [cue(0), cue(3)]
    speakers.register(gallery, recording(gallery, 1), cues, 1, "First")
    assert speakers.suggest(gallery, recording(gallery, 2), cues) == {1: "First"}
    speakers.forget(gallery, "First")
    assert speakers.suggest(gallery, recording(gallery, 3), cues) == {}
    speakers.register(gallery, recording(gallery, 4), cues, 1, "Other")
    assert speakers.suggest(gallery, recording(gallery, 5), cues) == {1: "Other"}
    assert calls == [gallery]


def test_missing_encoder_explains_setup_without_registering(gallery, monkeypatch):
    def missing(state):
        raise ImportError("mlx-audio")

    monkeypatch.setattr(speakers.voice, "load_encoder", missing)
    with pytest.raises(RuntimeError, match="jimaku setup profile"):
        speakers.register(gallery, recording(gallery, 1), [cue(0), cue(3)], 1, "Name")
    assert speakers.profiles(gallery) == {}
