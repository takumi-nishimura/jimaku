import importlib.util
import io
import json
from pathlib import Path

import pytest

spec = importlib.util.spec_from_file_location(
    "receive", Path(__file__).resolve().parents[1] / "runtime/session_receive.py"
)
assert spec and spec.loader
rx = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rx)


def packet():
    row = dict(
        start=0,
        end=0.5,
        source="えっと、明日。",
        text="明日．",
        version=1,
        rules=["filler"],
    )
    log = json.dumps(row).encode() + b"\n"
    return rx.HEADER.pack(b"JMK1", 1700000000000, 32000, len(log)) + bytes(32000) + log


def test_receive(tmp_path):
    data = packet()
    dest = rx.receive(io.BytesIO(data), tmp_path)
    assert (dest / "audio.caf").read_bytes()[:4] == b"caff"
    event, end = map(json.loads, (dest / "events.jsonl").read_text().splitlines())
    assert event["source"] == "えっと、明日。"
    assert event["cleanup"]["text"] == "明日．"
    assert end["end"] == 1
    with pytest.raises(FileExistsError):
        rx.receive(io.BytesIO(data), tmp_path)


@pytest.mark.parametrize("n", [3, 100, -1])
def test_interrupted(tmp_path, n):
    with pytest.raises(EOFError):
        rx.receive(io.BytesIO(packet()[:n]), tmp_path)
    assert not list(tmp_path.iterdir())


def test_speaker_windows_and_nano(tmp_path):
    row = dict(
        start=0,
        end=1,
        source="発話",
        text="発話",
        rules=[],
        version=1,
        engine="cohere-2-nano-v24",
        turns=[dict(start=0, end=0.5, speaker=1), dict(start=0.5, end=1, speaker=2)],
    )
    bad = {**row, "start": 1, "end": 2}
    (tmp_path / "transcript.jsonl").write_text(
        json.dumps(row) + "\n" + json.dumps(bad) + "\n"
    )
    rx.convert(tmp_path, 1700000000000, 32000)
    info = json.loads((tmp_path / "session.json").read_text())
    assert info["engine"] == row["engine"] and info["speakers"]
    events = list(map(json.loads, (tmp_path / "events.jsonl").read_text().splitlines()))
    assert [e["seq"] for e in events] == [1, 2, 3, 4]
    assert events[0]["kind"] == "speaker_window" and events[0]["turns"] == row["turns"]
    assert [e["utterance"] for e in events[1:3]] == [1, 2]


def test_auto_recording_preserves_both_languages(tmp_path):
    rows = [
        dict(
            start=i,
            end=i + 1,
            source=text,
            text=text,
            version=1,
            rules=[],
            inputLanguage="auto",
            language=lang,
        )
        for i, (lang, text) in enumerate([("ja", "資料です"), ("en", "Hello.")])
    ]
    (tmp_path / "transcript.jsonl").write_text(
        "".join(json.dumps(r) + "\n" for r in rows)
    )
    rx.convert(tmp_path, 1700000000000, 32000)
    assert json.loads((tmp_path / "session.json").read_text())["language"] == "auto"
    events = list(map(json.loads, (tmp_path / "events.jsonl").read_text().splitlines()))
    assert [e["language"] for e in events[:-1]] == ["ja", "en"]
