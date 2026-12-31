"""Exercise replay alignment and redaction with synthetic data."""

import json
import subprocess
import sys
from pathlib import Path

import pytest
from compare import compare


def write(path, rows):
    path.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    return path


BASE = {"utterance": 1, "start": 0, "end": 1, "source": "private", "text": "private"}


def test_pair_by_id_and_ignore_saved_display(tmp_path):
    second = {**BASE, "utterance": 2, "text": ""}
    third = {**BASE, "utterance": 3}
    before = write(tmp_path / "a", [BASE, second, third])
    after = write(
        tmp_path / "b",
        [
            {**third, "previous": "edited"},
            {**second, "text": "restored"},
            {**BASE, "text": ""},
        ],
    )
    assert compare(before, after) == {
        "total": 3,
        "changed": 2,
        "newly_empty": [1],
        "restored_from_empty": [2],
        "changed_ids": [1, 2],
    }


@pytest.mark.parametrize(
    "rows",
    [
        [],
        [BASE, BASE],
        [{**BASE, "source": "other"}],
        [{**BASE, "start": 0.5}],
        [{**BASE, "end": 2}],
        [{**BASE, "utterance": 2}],
        [{**BASE, "text": None}],
    ],
)
def test_reject_mismatched_or_invalid_rows(tmp_path, rows):
    with pytest.raises(ValueError):
        compare(write(tmp_path / "a", [BASE]), write(tmp_path / "b", rows))


def test_cli_keeps_text_private(tmp_path):
    before = write(tmp_path / "a", [BASE])
    after = write(tmp_path / "b", [{**BASE, "text": "private edit"}])
    result = subprocess.run(
        [sys.executable, Path(__file__).with_name("compare.py"), before, after],
        text=True,
        capture_output=True,
        check=True,
    )
    assert json.loads(result.stdout)["changed"] == 1
    assert "private" not in result.stdout + result.stderr
