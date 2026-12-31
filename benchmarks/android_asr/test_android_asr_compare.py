"""Test parsing and paired scoring without an SDK, device or recordings."""

import json
import struct
import sys
from types import SimpleNamespace

import asr_compare as compare
import pytest


def output(text):
    return f"0.2\n0.3\t410\t0\t{text.encode().hex()}\n".encode()


def test_rejects_truncated_run():
    with pytest.raises(ValueError, match="Incomplete"):
        compare.parse(output("test"), "nano", 2)


def test_empty_hypothesis():
    assert compare.parse(output(""), "nano", 1)[1][0][2] == ""
    assert compare.distance("空白", "") == 2


def test_same_samples_and_no_plaintext_by_default(tmp_path, monkeypatch, capsys):
    refs = tmp_path / "refs.json"
    refs.write_text('["日本Ａ．"]', encoding="utf-8")
    monkeypatch.setattr(
        sys, "argv", ["compare", "--local", ".", "--references", str(refs), "audio"]
    )
    monkeypatch.setattr(compare, "read_clip", lambda _: bytes(64000))
    inputs = []

    def run(command, **kwargs):
        inputs.append(kwargs["input"])
        text = '[[{"text":"日"}],[{"text":"本a"}]]' if command[-1] == "tiny" else "日本"
        return SimpleNamespace(stdout=output(text))

    monkeypatch.setattr(compare.subprocess, "run", run)
    compare.main()
    assert inputs == [struct.pack("<I", 16000) + bytes(64004)] * 2
    result = json.loads(capsys.readouterr().out)
    assert result["tiny"]["cer"] == 0
    assert result["nano"]["cer"] == 1 / 3
    assert result["nano"]["rtf"] == 0.3
    assert "text" not in result["tiny"]["clips"][0]


def test_incomplete_result_keeps_the_next_clip():
    rows = compare.parse(b"0.1\n0.2\t33\t2\t\n0.3\t44\t0\t41\n", "nano", 2)[1]
    assert rows == [(0.2, 33, "", 2), (0.3, 44, "A", 0)]


def test_paced_timing_counts_short_tail_and_resets_between_clips():
    events = (
        '0.1\n0.081\t0.001\t[{"type":"partial","open":[{"text":"abc"}]}]\n'
        '0.12\t0.03\t[{"type":"commit","words":[{"text":"abc"}]}]\n'
        "end\t0.2\n0.08\t0.001\t[]\nend\t0.1\n"
    ).encode()
    audio = [bytes(5760), bytes(5120)]
    result = compare.parse_live(events, audio)
    one, two = result["clips"]
    assert one["first_text_s"] == 0.081
    assert one["first_commit_s"] == 0.12
    assert one["pushes"][-1]["lag_s"] == pytest.approx(0.03)
    assert two["first_text_s"] is two["first_commit_s"] is None
    assert "abc" not in json.dumps(result)
    with pytest.raises(ValueError):
        compare.parse_live(events, audio[:1])
    with pytest.raises(ValueError):
        compare.parse_live(events, audio * 2)
