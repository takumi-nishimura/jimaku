"""Search only validated local transcript projections, never ASR or candidate logs."""

import json
import os
from pathlib import Path
import subprocess

import pytest

from runtime import meeting_search, session_edits
from Tests.test_session_edits import change, event, journal


def write(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False))


def fixture(root, stamp="1798707587712"):
    folder = root / f"android-{stamp}"
    run = folder / "reprocessed" / "run1"
    run.mkdir(parents=True)
    dest = folder / "sync-export"
    dest.mkdir()
    write(folder / "session.json", dict(id=stamp, schema=1, recording=True))
    write(folder / "end.json", dict(status="stopped"))
    write(run / "session.json", dict(schema=1, reprocessOf=stamp))
    write(run / "end.json", dict(status="complete"))
    write(
        folder / "android.json",
        dict(
            id=stamp,
            macSpeakers={"2": "Ｓａｍ"},
            speakers={"1": "Live"},
            result="a" * 64,
        ),
    )
    write(
        dest / "transcript.json",
        dict(
            recording=folder.name,
            run=run.name,
            utterances=[
                dict(
                    start=0,
                    end=1,
                    speaker=2,
                    name="Ｓａｍ",
                    text="ＡＳＲ\n設計",
                    original="private",
                    suggestion="candidate",
                ),
                dict(start=1, end=2, speaker=1, name="Live", text="asr next"),
            ],
        ),
    )
    return folder


def run(root, *args):
    return subprocess.run(
        [Path(__file__).resolve().parents[1] / "jimaku", "meeting", "search", *args],
        env={**os.environ, "JIMAKU_SESSIONS_DIR": str(root)},
        capture_output=True,
        text=True,
    )


def test_cli_projection_order_limits_and_confirmed_names(tmp_path):
    older = fixture(tmp_path)
    newer = fixture(tmp_path, "1798707587713")
    before = {p: p.stat().st_mtime_ns for p in tmp_path.rglob("*")}
    result = run(tmp_path, "AsR", "--limit", "3")
    assert result.returncode == 0 and not result.stderr
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    assert rows == [
        dict(
            recording=newer.name,
            run="run1",
            start=0,
            end=1,
            name="Ｓａｍ",
            text="ＡＳＲ\n設計",
        ),
        dict(recording=newer.name, run="run1", start=1, end=2, text="asr next"),
        dict(
            recording=older.name,
            run="run1",
            start=0,
            end=1,
            name="Ｓａｍ",
            text="ＡＳＲ\n設計",
        ),
    ]
    hits = run(
        tmp_path / "missing", "設計", "--root", str(tmp_path), "--speaker", "sam"
    )
    assert len(hits.stdout.splitlines()) == 2
    for speaker in ("Sa", "Live", "candidate"):
        assert not list(meeting_search.search(tmp_path, "ASR", speaker, 20))
    assert not list(meeting_search.search(tmp_path, "private", None, 20))
    assert before == {p: p.stat().st_mtime_ns for p in tmp_path.rglob("*")}


def test_interrupted_edit_never_exposes_the_previous_text(tmp_path):
    folder = fixture(tmp_path)
    phone = folder / "android.json"
    transcript = folder / "sync-export/transcript.json"
    history = journal(event("a" * 64, change(text="corrected", speaker=2)))
    (folder / "edits.json").write_bytes(history)
    assert not list(meeting_search.search(tmp_path, "asr", None, 20))
    write(
        phone, dict(json.loads(phone.read_text()), edits=session_edits.digest(history))
    )
    assert not list(meeting_search.search(tmp_path, "asr", None, 20))
    doc = json.loads(transcript.read_text())
    doc["utterances"][0]["text"] = "corrected"
    write(transcript, doc)
    assert len(list(meeting_search.search(tmp_path, "correct", None, 20))) == 1


@pytest.mark.parametrize(
    "problem",
    [
        "private",
        "private_run",
        "private_export",
        "incomplete",
        "foreign",
        "mismatch",
        "escape",
        "oversized",
        "invalid",
        "link",
        "hardlink",
    ],
)
def test_untrusted_exports_skipped_without_breaking_search(
    tmp_path, problem, monkeypatch
):
    folder = fixture(tmp_path)
    good = fixture(tmp_path, "1798707587711")
    transcript = folder / "sync-export/transcript.json"
    replay = folder / "reprocessed/run1"
    if problem == "private":
        (folder / ".confidential").touch()
    elif problem == "private_run":
        (replay / ".confidential").touch()
    elif problem == "private_export":
        (transcript.parent / ".confidential").touch()
    elif problem == "incomplete":
        write(replay / "end.json", dict(status="stopped"))
    elif problem == "foreign":
        write(replay / "session.json", dict(schema=1, reprocessOf="another"))
    elif problem == "mismatch":
        write(transcript, dict(json.loads(transcript.read_text()), recording=good.name))
    elif problem == "escape":
        write(
            transcript,
            dict(json.loads(transcript.read_text()), run="../reprocessed/run1"),
        )
    elif problem == "oversized":
        monkeypatch.setattr(meeting_search, "MAX_BYTES", transcript.stat().st_size)
        with transcript.open("ab") as output:
            output.write(b" ")
    elif problem == "invalid":
        transcript.write_bytes(b"{")
    elif problem == "link":
        replay.rename(tmp_path / "external")
        replay.symlink_to(tmp_path / "external")
    elif problem == "hardlink":
        os.link(transcript, tmp_path / "other")
    assert {
        r["recording"] for r in meeting_search.search(tmp_path, "asr", None, 20)
    } == {good.name}


@pytest.mark.parametrize(
    "args",
    [(" ",), ("x", "--limit", "0"), ("x", "--limit", "1001"), ("x", "--speaker", "")],
)
def test_invalid_arguments(tmp_path, args):
    assert run(tmp_path, *args).returncode == 2
