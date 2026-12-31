"""Exercise the Android edit journal and the unmodified phone transcript contract."""

import hashlib
import json
import os
from types import SimpleNamespace

import pytest

from runtime import session_edits as edits, session_sync as sync, speaker_cli
from Tests.test_session_sync import Phone, complete


def change(**values):
    return dict(
        dict(
            row=0,
            part=0,
            start=0,
            end=1,
            original="test <tag>",
            originalSpeaker=1,
            text="edited\n<fix>",
            speaker=2,
        ),
        **values,
    )


def event(base, *changes, source="mac"):
    return dict(source=source, base=base, at=1000, changes=list(changes))


def journal(*events):
    return json.dumps(dict(version=1, events=list(events)), ensure_ascii=False).encode()


class EditedPhone(Phone):
    def __init__(self):
        self.entry = dict(self.row(), speakerSuggestions=1, macSpeakers={})
        self.calls = []
        self.history = b""
        self.data_sent = None
        self.names = None

    def edit(self, *events):
        self.history = journal(*events)
        self.entry["edits"] = edits.digest(self.history)

    def request(self, path, body=None, packet=None):
        self.calls.append(path.split("/")[1])
        if path == "/list":
            return json.dumps([self.entry]).encode()
        if path.startswith("/edits/"):
            assert (
                path
                == f"/edits/{self.entry['id']}/{self.entry['hash']}/{self.entry['edits']}"
            )
            return self.history
        if path.startswith("/result/"):
            assert body is not None and edits.digest(body) == path.split("/")[-1]
            self.data_sent = body
            self.entry["result"] = edits.digest(body)
            return b"ok"
        if path.startswith("/candidates/"):
            assert (
                path
                == f"/candidates/{self.entry['id']}/{self.entry['hash']}/{self.entry['result']}"
            )
            assert body is not None
            proposal = json.loads(body)
            assert proposal["edits"] == self.entry.get("edits", "")
            self.names = proposal["names"]
            return str(len(self.names)).encode()
        return super().request(path, body, packet)


@pytest.fixture
def shared(tmp_path, monkeypatch):
    phone = EditedPhone()
    monkeypatch.setenv("JIMAKU_STATE", str(tmp_path))
    args = SimpleNamespace(
        root=tmp_path,
        preview=False,
        no_reprocess=False,
        wait=True,
        suggest_speakers=False,
    )
    monkeypatch.setattr(
        sync, "reprocess", lambda cli, folder, row, terms: complete(folder)
    )
    sync.sync("jimaku", args, phone)
    folder = tmp_path / f"android-{phone.entry['id']}"
    assert (
        json.loads((folder / "android.json").read_text())["result"]
        == phone.entry["result"]
    )
    return phone, folder, args


def test_edit_overlay_and_undo_preserve_wire_data(shared):
    phone, folder, args = shared
    events = folder / "reprocessed/run1/events.jsonl"
    original = events.read_bytes()
    base = phone.entry["result"]
    before = event(base, change())
    live = event(edits.digest(b""), change(part=1, text="other"), source="live")
    phone.edit(live, before)
    phone.entry["macSpeakers"] = {"2": "<Test>"}
    args.preview = True
    sync.sync("jimaku", args, phone)
    assert "edits" not in phone.calls and not (folder / "edits.json").exists()
    args.preview = False
    sync.sync("jimaku", args, phone)
    assert (folder / "edits.json").read_bytes() == phone.history
    out = folder / "sync-export"
    assert (
        "**&lt;Test&gt;** edited<br>&lt;fix&gt;" in (out / "transcript.md").read_text()
    )
    row = json.loads((out / "transcript.json").read_text())["utterances"][0]
    assert row == dict(
        start=0, end=1, speaker=2, is_self=False, text="edited\n<fix>", name="<Test>"
    )
    cues, names = speaker_cli.recording(folder)
    assert cues[0].speaker == 2 and names == {"2": "<Test>"}
    sync.sync("jimaku", args, phone)
    assert phone.calls.count("edits") == 1
    undo = event(base, change(speaker=1, text="test <tag>"))
    phone.edit(live, before, dict(undo, undo=True))
    sync.sync("jimaku", args, phone)
    assert "**自分** test &lt;tag&gt;" in (out / "transcript.md").read_text()
    assert events.read_bytes() == original and phone.downloads == 1
    assert phone.calls.count("result") == 1


@pytest.mark.parametrize("protect", ["name", "text"])
def test_new_reprocessing_does_not_displace_reviewed_version(shared, protect):
    phone, folder, args = shared
    base = phone.entry["result"]
    if protect == "name":
        phone.entry["macSpeakers"] = {"1": "Name"}
    else:
        phone.edit(event(base, change()))
    first = folder / "reprocessed/run1"
    first.rename(first.with_name("old"))
    complete(folder)
    events = first / "events.jsonl"
    events.write_text(events.read_text().replace("test <tag>", "newer"))
    os.utime(first, (2_000_000_000, 2_000_000_000))
    sync.sync("jimaku", args, phone)
    assert phone.calls.count("result") == 1
    assert "newer" not in (folder / "sync-export/transcript.md").read_text()
    if protect == "name":
        phone.entry["macSpeakers"] = {}
    else:
        phone.edit(
            event(base, change()), event(base, change(speaker=1, text="test <tag>"))
        )
    sync.sync("jimaku", args, phone)
    assert phone.calls.count("result") == 2
    assert "newer" in (folder / "sync-export/transcript.md").read_text()


@pytest.mark.parametrize(
    "issue", ["hash", "truncated", "branch", "missing", "oversize", "link"]
)
def test_invalid_updates_do_not_replace_history_or_ack(shared, issue):
    phone, folder, args = shared
    base = phone.entry["result"]
    phone.edit(event(base, change()))
    sync.sync("jimaku", args, phone)
    history = folder / "edits.json"
    saved = history.read_bytes()
    ack = phone.calls.count("ack")
    if issue == "hash":
        phone.entry["edits"] = "a" * 64
    elif issue == "truncated":
        phone.edit()
    elif issue == "branch":
        phone.edit(event(base, change(text="a different change")))
    elif issue == "missing":
        phone.entry.pop("edits")
    elif issue == "oversize":
        phone.edit(event(base, change(text="a" * edits.LIMIT)))
    else:
        backup = folder / "original"
        history.rename(backup)
        history.symlink_to(backup)
    with pytest.raises(ValueError, match="同期失敗"):
        sync.sync("jimaku", args, phone)
    assert history.read_bytes() == saved and phone.calls.count("ack") == ack


@pytest.mark.parametrize(
    "invalid",
    [
        change(row=1),
        change(original="wrong"),
        change(originalSpeaker=2),
        change(start=0.1),
        change(end=2),
        change(original="forged", text="forged", speaker=1),
    ],
)
def test_bad_original_does_not_poison_the_next_sync(shared, invalid):
    phone, folder, args = shared
    base = phone.entry["result"]
    first = event(base, change())
    phone.edit(first)
    sync.sync("jimaku", args, phone)
    saved = phone.history
    ack = phone.calls.count("ack")
    phone.edit(first, event(base, invalid))
    with pytest.raises(ValueError, match="同期失敗"):
        sync.sync("jimaku", args, phone)
    assert phone.calls.count("ack") == ack
    assert (folder / "edits.json").read_bytes() == saved
    assert json.loads((folder / "android.json").read_text())["edits"] == edits.digest(
        saved
    )
    phone.edit(first, event(base, change(text="corrected")))
    sync.sync("jimaku", args, phone)
    assert "corrected" in (folder / "sync-export/transcript.md").read_text()


@pytest.mark.parametrize(
    "values",
    [
        {"result": "", "macSpeakers": {"1": "Someone"}},
        {"result": "not-a-hash"},
        {"macSpeakers": {"1": "A" * 65}},
        {"macSpeakers": {"27": "Name"}},
    ],
)
def test_invalid_name_metadata_is_not_accepted(shared, values):
    phone, folder, args = shared
    saved = (folder / "android.json").read_bytes()
    phone.entry.update(values)
    with pytest.raises(ValueError, match="同期失敗"):
        sync.sync("jimaku", args, phone)
    assert (folder / "android.json").read_bytes() == saved


def test_suggestions_require_opt_in_and_confirmation(shared, monkeypatch):
    phone, folder, args = shared
    monkeypatch.setattr(
        speaker_cli.speaker_profiles, "suggest", lambda *a: {2: "Candidate"}
    )
    phone.edit(event(phone.entry["result"], change()))
    sync.sync("jimaku", args, phone)
    assert "candidates" not in phone.calls
    args.suggest_speakers = True
    sync.sync("jimaku", args, phone)
    assert phone.names == {"2": "Candidate"}
    md = folder / "sync-export/transcript.md"
    assert "Candidate" not in md.read_text()
    phone.entry["macSpeakers"] = {"2": "Confirmed"}
    sync.sync("jimaku", args, phone)
    assert "Confirmed" in md.read_text() and phone.names == {}
    assert not (folder.parent / "speaker-profiles").exists()


@pytest.mark.parametrize(
    "field,value",
    [
        ("speaker", 27),
        ("row", -1),
        ("part", 1),
        ("text", ""),
        ("end", float("nan")),
        ("originalSpeaker", True),
    ],
)
def test_reject_invalid_edits(field, value):
    with pytest.raises(ValueError):
        edits.parse(
            journal(event(hashlib.sha256(b"x").hexdigest(), change(**{field: value})))
        )


def test_register_only_confirmed_name_and_assignment(shared, monkeypatch):
    phone, folder, args = shared
    phone.edit(event(phone.entry["result"], change()))
    calls = []
    monkeypatch.setattr(
        speaker_cli.speaker_profiles, "register", lambda *a: calls.append(a)
    )
    monkeypatch.setattr("sys.argv", ["speaker", "register", str(folder), "B"])
    sync.sync("jimaku", args, phone)
    with pytest.raises(ValueError, match="確認"):
        speaker_cli.main()
    phone.entry["macSpeakers"] = {"2": "Test"}
    sync.sync("jimaku", args, phone)
    speaker_cli.main()
    assert calls[0][2][0].speaker == 2 and calls[0][3:] == (2, "Test")
    monkeypatch.setattr(
        "sys.argv", ["speaker", "register", str(folder), "B", "--name", "Another"]
    )
    with pytest.raises(ValueError, match="一致"):
        speaker_cli.main()
    assert len(calls) == 1


def test_term_candidates_are_active_manual_edits_only(shared, capsys):
    phone, folder, args = shared
    live = edits.digest(b"")
    high = phone.entry["result"]
    before = change(original="エルエムの機能", text="LMの機能")
    after = dict(before, text="LLMの機能")
    phone.edit(
        event(live, before, source="live"),
        event(live, after, source="live"),
        event(high, change(text="test <tag>")),
        event("a" * 64, before),
    )
    sync.sync("jimaku", args, phone)
    original = (folder / "edits.json").read_bytes()
    capsys.readouterr()
    sync.suggest_terms([folder], manual=True)
    assert json.loads(capsys.readouterr().out) == {
        "from": "エルエム",
        "to": "LLM",
        "count": 1,
    }
    assert (folder / "edits.json").read_bytes() == original
    (folder / ".confidential").touch()
    with pytest.raises(ValueError):
        sync.suggest_terms([folder], manual=True)
