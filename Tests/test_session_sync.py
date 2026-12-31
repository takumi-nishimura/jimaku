import hashlib
import io
import json
import subprocess

import pytest

from runtime import session_sync as sync


class Phone:
    pin = "a" * 64
    data = bytes(32000)
    downloads = 0

    def request(self, path, body=None, packet=None):
        if packet:
            self.downloads += 1
            packet.copy(io.BytesIO(self.data))

    def row(self):
        return dict(
            id="1798707587712",
            hash=hashlib.sha256(self.data).hexdigest(),
            size=len(self.data),
            log=0,
            title="meeting",
            marks=["1"],
            speakers={"1": "A"},
        )


def test_delta(tmp_path):
    phone = Phone()
    r = phone.row()
    assert sync.pull(phone, tmp_path, r, True) is None
    assert phone.downloads == 0
    folder = sync.pull(phone, tmp_path, r)
    assert folder is not None
    r.update(title="new title", marks=["0"])
    sync.pull(phone, tmp_path, r)
    assert phone.downloads == 1
    saved = json.loads((folder / "android.json").read_text())
    assert saved["title"] == "new title" and saved["marks"] == ["0"]
    with pytest.raises(ValueError):
        sync.pull(phone, tmp_path, dict(r, hash="b" * 64))
    (folder / ".confidential").touch()
    with pytest.raises(ValueError):
        sync.pull(phone, tmp_path, r)


@pytest.mark.parametrize("data", [b"cut", b"X" * 32000])
def test_incomplete(tmp_path, data):
    phone = Phone()
    row = phone.row()
    phone.data = data
    with pytest.raises((EOFError, ValueError)):
        sync.pull(phone, tmp_path, row)
    assert not list(tmp_path.iterdir())


def test_discovery(monkeypatch):
    def browse(*a, **kw):
        raise subprocess.TimeoutExpired(
            "dns-sd",
            4,
            output=b"Jimaku-deadbeef._jimaku._tcp SRV 0 0 12345 phone.local.\n" * 2,
        )

    monkeypatch.setattr(sync.subprocess, "run", browse)
    assert sync.discover() == "phone.local:12345"


def test_resend(monkeypatch, tmp_path):
    data = b'{"text":"ok"}\n'
    monkeypatch.setattr(sync, "result", lambda _: data)
    calls = []
    phone = Phone()
    monkeypatch.setattr(phone, "request", lambda path, body: calls.append(body))
    r = phone.row()
    assert sync.send(phone, tmp_path, r)
    assert sync.send(phone, tmp_path, dict(r, result=hashlib.sha256(data).hexdigest()))
    assert calls == [data]


@pytest.mark.parametrize("mode", ["auto", "ja", "en", None])
def test_reprocess_uses_recording_language(mode, tmp_path, monkeypatch):
    import types

    phone = Phone()
    row = phone.row()
    if mode:
        row["language"] = mode
    request = phone.request

    def respond(path, body=None, packet=None):
        if path == "/list":
            return json.dumps([row]).encode()
        return request(path, body, packet)

    monkeypatch.setattr(phone, "request", respond)
    calls = []
    run = subprocess.run

    def record(argv, **kwargs):
        if argv[0] != "jimaku":
            return run(argv, **kwargs)
        calls.append((argv, kwargs["env"]["JIMAKU_ANDROID_BILINGUAL"]))
        return subprocess.CompletedProcess(argv, 0)

    monkeypatch.setattr(subprocess, "run", record)
    sync.sync(
        "jimaku",
        types.SimpleNamespace(
            root=tmp_path, preview=False, no_reprocess=False, wait=False
        ),
        phone,
    )
    argv, flag = calls[0]
    assert argv[argv.index("--from") + 1] == (mode or "ja")
    assert ("--whole-file" in argv) == (mode == "auto")
    assert flag == ("1" if mode == "auto" else "0")
    assert json.loads(
        (tmp_path / ("android-" + row["id"]) / "session.json").read_text()
    )["language"] == (mode or "ja")


def test_terms_three_way_merge():
    old = {"unchanged": "A", "deleted": "B", "edited": "C"}
    local = {"unchanged": "A", "edited": "C", "local": "D"}
    remote = {**old, "edited": "new", "phone": "E"}
    assert sync.merge_terms(old, local, remote) == {
        "unchanged": "A",
        "edited": "new",
        "local": "D",
        "phone": "E",
    }
    with pytest.raises(ValueError, match="競合"):
        sync.merge_terms(old, local, dict(remote, deleted="new"))


def test_terms_roundtrip_and_preview(tmp_path):
    class Client:
        pin = "a" * 64
        terms = {"phone": "B"}

        def request(self, path, body=None):
            assert path == "/terms"
            if body is None:
                return json.dumps(self.terms).encode()
            payload = json.loads(body)
            assert json.loads(payload["before"]) == self.terms
            self.terms = payload["after"]
            return b"ok"

    c = Client()
    path = tmp_path / "terms.json"
    path.write_text('{"local":"A"}')
    sync.sync_terms(c, tmp_path, path, True)
    assert c.terms == {"phone": "B"} and json.loads(path.read_text()) == {"local": "A"}
    sync.sync_terms(c, tmp_path, path, False)
    assert c.terms == json.loads(path.read_text()) == {"local": "A", "phone": "B"}
    del c.terms["local"]
    sync.sync_terms(c, tmp_path, path, False)
    assert json.loads(path.read_text()) == {"phone": "B"}
    path.write_text("{}")
    sync.sync_terms(c, tmp_path, path, False)
    assert c.terms == {}


@pytest.mark.parametrize(
    "invalid",
    [[], {"": "x"}, {"abc": 10}, {"bad": "\n"}, {"word": " "}, {"a": "x" * 97}],
)
def test_invalid_terms(invalid):
    with pytest.raises(ValueError):
        sync.terms_data(invalid)


def test_suggestions_are_review_only(monkeypatch, tmp_path, capsys):
    run = tmp_path / "reprocessed"
    monkeypatch.setattr(sync.watch, "reprocessed_session", lambda p: run)

    def records(path, raw_source):
        assert raw_source
        term = "エルエム" if path == tmp_path else "LLM"
        return ([sync.export.UtteranceRecord(1, 0, 1, term + "の使い方")], [], [], [])

    monkeypatch.setattr(sync.export, "load_session_records", records)
    sync.suggest_terms([tmp_path])
    assert json.loads(capsys.readouterr().out) == {
        "from": "エルエム",
        "to": "LLM",
        "count": 1,
    }
    assert not list(tmp_path.iterdir())
